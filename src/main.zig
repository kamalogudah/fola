const std = @import("std");
const fola = @import("fola");

const prism = fola.prism;
const ast = fola.ast;
const translator = fola.translator;
const env_mod = fola.env;
const eval_mod = fola.eval;
const loader = fola.loader;
const type_checker = fola.type_checker;
const repl = @import("repl.zig");

const usage =
    \\Fola runs Ruby-like programs. Ruby syntax and library support are partial.
    \\
    \\Usage:
    \\  fola                         Start the REPL or evaluate piped input
    \\  fola run [options] FILE ...  Run FILE with the remaining arguments in ARGV
    \\  fola parse FILE              Print the translated Fola AST
    \\  fola spec [--mspec] [PATHS]  Run FolaSpec tests or use the ruby/spec shim
    \\  fola doc [options] FILES     Generate HTML or Markdown documentation
    \\  fola build [options] FILE    Bundle source with a runtime (default wasm32-wasi)
    \\  fola extension build SRC.zig -o LIB
    \\                               Build a native extension with Zig
    \\  fola --version               Print the Fola and Prism versions
    \\
    \\Run options:
    \\  --vm             Fail if bytecode compilation fails
    \\  --tree-walker    Use the AST evaluator
    \\  --profile[=PATH] Profile with the tree walker, even with --vm
    \\  -I DIR           Add a directory to the load path
    \\  --sandbox        Restrict file changes, processes, network and native code
    \\  --sandbox-root=DIR  --sandbox-writable  --allow-net=HOSTS  --safe=N
    \\
    \\By default, run tries bytecode and falls back to the tree walker on
    \\compilation failure. In auto mode, source containing "folaspec" uses
    \\the tree walker. FOLA_ENGINE sets the default (auto, vm or tree_walker).
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [4096]u8 = undefined;
    // Streaming, not positional: `Process.spawn`/`fork` children share
    // stdout's file offset, and positional writes would overwrite theirs
    // when it's redirected to a file.
    var stdout_file_writer: std.Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_file_writer.interface;

    const args = try init.minimal.args.toSlice(gpa);

    if (args.len < 2) {
        try repl.run(init, gpa, stdout, stderr);
        return;
    }

    const command = args[1];

    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        try stdout.writeAll(usage);
        try stdout.flush();
        return;
    }

    if (std.mem.eql(u8, command, "extension")) {
        try @import("extension_cli.zig").run(init, gpa, args[2..], stdout, stderr);
        return;
    }

    if (std.mem.eql(u8, command, "spec")) {
        try @import("spec_cli.zig").run(init, gpa, args[2..], stdout, stderr);
        return;
    }

    if (std.mem.eql(u8, command, "build")) {
        @import("build_cli.zig").run(init, gpa, args[2..], stdout, stderr) catch |err| switch (err) {
            error.InvalidUsage, error.CompilationFailed => std.process.exit(1),
            else => return err,
        };
        return;
    }

    if (std.mem.eql(u8, command, "doc")) {
        try @import("doc_cli.zig").run(gpa, io, args[2..], stdout, stderr);
        return;
    }

    if (std.mem.eql(u8, command, "--version")) {
        try stdout.print("Fola {s} (Prism {s})\n", .{ build_options.version, prism.version() });
        try stdout.flush();
        return;
    }

    if (std.mem.eql(u8, command, "parse") or std.mem.eql(u8, command, "run")) {
        // `-I dir` / `-Idir` options before the file add to `$LOAD_PATH`.
        // `--profile[=PATH]` profiles the whole run (see `finishProfile`).
        // The security options (`--sandbox`, ...) are in `SecurityOptions`.
        var lib_paths: std.ArrayList([]const u8) = .empty;
        var profile: ?ProfileOutput = null;
        var security_options: SecurityOptions = .{};
        // `--vm` runs on the bytecode VM, `--tree-walker` on the evaluator;
        // `FOLA_ENGINE` (`vm`, `auto` or `tree_walker`) sets the default, which is
        // `auto`: the VM, falling back to the tree walker for a program the
        // compiler can't handle yet.
        var engine: Engine = if (init.environ_map.get("FOLA_ENGINE")) |name| (std.meta.stringToEnum(Engine, name) orelse .auto) else .auto;
        var file_index: usize = 2;
        while (file_index < args.len and (std.mem.startsWith(u8, args[file_index], "-I") or isProfileFlag(args[file_index]) or isEngineFlag(args[file_index]) or SecurityOptions.isFlag(args[file_index]))) : (file_index += 1) {
            if (isEngineFlag(args[file_index])) {
                engine = if (std.mem.eql(u8, args[file_index], "--vm")) .vm else .tree_walker;
                continue;
            }
            if (SecurityOptions.isFlag(args[file_index])) {
                security_options.parse(gpa, args[file_index]) catch |err| {
                    try stderr.print("Error: invalid option '{s}': {s}\n", .{ args[file_index], @errorName(err) });
                    try stderr.flush();
                    return error.InvalidUsage;
                };
                continue;
            }
            if (isProfileFlag(args[file_index])) {
                const flag = args[file_index];
                profile = .{ .path = if (flag.len > "--profile=".len) flag["--profile=".len..] else null };
                continue;
            }
            if (args[file_index].len > 2) {
                try lib_paths.append(gpa, args[file_index][2..]);
            } else {
                file_index += 1;
                if (file_index >= args.len) break;
                try lib_paths.append(gpa, args[file_index]);
            }
        }
        if (init.environ_map.get("FOLALIB")) |folalib| {
            var it = std.mem.tokenizeScalar(u8, folalib, ':');
            while (it.next()) |dir| try lib_paths.append(gpa, dir);
        }

        if (file_index >= args.len) {
            try stderr.print("Error: {s} requires a file path\n", .{command});
            try stderr.flush();
            return error.InvalidUsage;
        }

        const file_path = args[file_index];
        const cwd: std.Io.Dir = .cwd();
        const source = cwd.readFileAlloc(io, file_path, gpa, .limited(10 * 1024 * 1024)) catch |err| {
            try stderr.print("Error reading '{s}': {s}\n", .{ file_path, @errorName(err) });
            try stderr.flush();
            return err;
        };
        defer gpa.free(source);

        // Parse with Prism
        const prism_arena = prism.pm_arena_new();
        defer prism.pm_arena_free(prism_arena);

        const root = prism.parse(prism_arena, source);

        // Translate to Fola AST
        var fola_ast_obj = ast.Ast.init(gpa);
        defer fola_ast_obj.deinit();

        var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
        defer trans.deinit();
        trans.file_path = file_path;
        const fola_ast = translator.translate(&trans, root);

        if (trans.hasErrors()) {
            for (trans.errors.items) |diag| {
                try stderr.print("{s}:{d}:{d}: {s}\n", .{ file_path, diag.line, diag.column, diag.message });
            }
            try stderr.flush();
        }

        if (std.mem.eql(u8, command, "parse")) {
            try stdout.print("--- Fola AST ---\n", .{});
            try ast.print(fola_ast, stdout, 0);
            try stdout.flush();
            return;
        }

        var checker = type_checker.Checker.init(gpa);
        defer checker.deinit();
        if (!try checker.check(fola_ast)) {
            for (checker.diagnostics.items) |diag| {
                try stderr.print("{s}:{d}:{d}: type error: {s}\n", .{ file_path, diag.loc.line, diag.loc.column, diag.message });
            }
            try stderr.flush();
            return error.TypeCheckFailed;
        }

        // FolaSpec's DSL is the tree-walker's: a program that uses it stays there.
        const uses_folaspec = engine == .auto and std.ascii.indexOfIgnoreCase(source, "folaspec") != null;
        if (engine != .tree_walker and profile == null and !uses_folaspec) {
            switch (try runOnVm(gpa, io, init.environ_map, fola_ast, loader.dataOffsetOf(source, root), args[file_index + 1 ..], file_path, lib_paths.items, security_options, stdout, stderr, engine == .vm)) {
                .done => return,
                .failed => std.process.exit(1),
                // The VM can't compile it (yet): the tree walker runs it.
                .unsupported => {},
            }
        }

        // Evaluate the translated AST on a collecting heap, so values the
        // script stops using are reclaimed. `FOLA_GC=0` uses the system
        // allocator instead (nothing is reclaimed until exit),
        // `FOLA_GC_STATS=1` reports collections on exit, and
        // `FOLA_GC_STRESS=N` collects every N allocations (for shaking out
        // GC bugs).
        const use_gc = fola.gc_heap.supported and !std.mem.eql(u8, init.environ_map.get("FOLA_GC") orelse "1", "0");
        const heap: ?*fola.gc_heap.Heap = if (use_gc) try fola.gc_heap.Heap.create(std.heap.smp_allocator, @frameAddress()) else null;
        defer if (heap) |h| h.destroy();
        if (heap) |h| {
            if (init.environ_map.get("FOLA_GC_STRESS")) |setting| h.stress_interval = std.fmt.parseInt(usize, setting, 10) catch 0;
        }
        defer if (heap) |h| if (init.environ_map.get("FOLA_GC_STATS") != null) reportGcStats(h, stderr);
        // Without the collecting heap (which reports its own), allocations
        // reach `Profile`'s memory profiler through a tracking wrapper.
        var tracking: fola.profiler.TrackingAllocator = .{ .child = std.heap.smp_allocator };
        const rt = if (heap) |h| h.allocator() else tracking.allocator();
        var env = env_mod.Environment.init(rt, null);
        defer env.deinit();
        if (heap) |h| {
            // The object registry must not keep objects alive: it lives
            // outside the heap, and drops what each collection frees.
            env.objects_allocator = std.heap.smp_allocator;
            h.after_sweep = .{ .context = &env, .func = pruneObjectRegistry };
        }
        env.io = io;
        env.home_dir = init.environ_map.get("HOME");
        env.tmp_dir = init.environ_map.get("TMPDIR");
        env.time_zone = init.environ_map.get("TZ");
        env.environ = init.environ_map;
        env.argv = args[file_index + 1 ..];
        env.lib_paths = lib_paths.items;
        env.script_path = file_path;
        env.active_path = file_path;
        env.debugger_hook = eval_mod.debuggerRepl;
        env.data_offset = loader.dataOffsetOf(source, root);
        loader.install(&env);
        security_options.apply(&env, gpa, io) catch |err| {
            try stderr.print("Error: cannot set up the sandbox: {s}\n", .{@errorName(err)});
            try stderr.flush();
            return err;
        };

        if (profile != null) fola.profiler.start(.{}) catch |err| {
            try stderr.print("Error: cannot start the profiler: {s}\n", .{@errorName(err)});
            try stderr.flush();
            return err;
        };

        // The `EXIT` trap runs however the script ends, before an uncaught
        // exception is reported (as in Ruby). Killing the main thread
        // (`Thread.main.kill`) ends the script normally, as in Ruby.
        if (eval_mod.eval(fola_ast, &env, rt, stdout)) |_| {} else |err| if (err != error.ThreadKilled) {
            eval_mod.runExitTrap(&env, rt, stdout) catch {};
            try stdout.flush();
            if (profile) |output| finishProfile(io, output, stderr);
            try eval_mod.reportError(stderr, file_path, err, &env);
            try stderr.flush();
            if (eval_mod.isRubyException(err)) std.process.exit(1);
            return err;
        }
        eval_mod.runExitTrap(&env, rt, stdout) catch |err| {
            try stdout.flush();
            if (profile) |output| finishProfile(io, output, stderr);
            try stderr.print("{s}: {s}\n", .{ file_path, eval_mod.errorMessage(err) });
            try stderr.flush();
            return err;
        };
        try stdout.flush();
        if (profile) |output| finishProfile(io, output, stderr);
        return;
    }

    try stderr.print("Unknown command: {s}\n", .{command});
    try stderr.flush();
    return error.InvalidUsage;
}

/// `fola run`'s security options, applied to the root scope before the
/// script starts (see `vm/security.zig`):
///
///   --sandbox             no file changes, processes, network or native code
///   --sandbox-root=DIR    confine all file access to DIR (implies --sandbox)
///   --sandbox-writable    allow file changes (inside the root, if any)
///   --allow-net=HOSTS     comma-separated network allow list (`host[:port]`,
///                         `*.domain`); on its own, restricts the network only
///   --safe=N              start at `$SAFE = N` (0..4)
const SecurityOptions = struct {
    sandbox: bool = false,
    root: ?[]const u8 = null,
    writable: bool = false,
    network: ?[]const fola.security.Rule = null,
    safe_level: u8 = 0,

    /// Whether any option changes the policy from its default.
    fn any(self: SecurityOptions) bool {
        return self.sandbox or self.root != null or self.network != null or self.safe_level != 0;
    }

    fn isFlag(arg: []const u8) bool {
        return std.mem.eql(u8, arg, "--sandbox") or std.mem.eql(u8, arg, "--sandbox-writable") or
            std.mem.startsWith(u8, arg, "--sandbox-root=") or std.mem.startsWith(u8, arg, "--allow-net=") or
            std.mem.startsWith(u8, arg, "--safe=");
    }

    fn parse(self: *SecurityOptions, allocator: std.mem.Allocator, arg: []const u8) !void {
        if (std.mem.eql(u8, arg, "--sandbox")) {
            self.sandbox = true;
        } else if (std.mem.eql(u8, arg, "--sandbox-writable")) {
            self.sandbox = true;
            self.writable = true;
        } else if (std.mem.startsWith(u8, arg, "--sandbox-root=")) {
            const dir = arg["--sandbox-root=".len..];
            if (dir.len == 0) return error.MissingDirectory;
            self.sandbox = true;
            self.root = dir;
        } else if (std.mem.startsWith(u8, arg, "--allow-net=")) {
            var rules: std.ArrayList(fola.security.Rule) = .empty;
            var it = std.mem.tokenizeScalar(u8, arg["--allow-net=".len..], ',');
            while (it.next()) |entry| try rules.append(allocator, try fola.security.Rule.parse(std.mem.trim(u8, entry, " ")));
            self.network = try rules.toOwnedSlice(allocator);
        } else if (std.mem.startsWith(u8, arg, "--safe=")) {
            const level = try std.fmt.parseInt(u8, arg["--safe=".len..], 10);
            if (level > fola.security.max_safe_level) return error.SafeLevelOutOfRange;
            self.safe_level = level;
        } else unreachable;
    }

    fn apply(self: SecurityOptions, env: *env_mod.Environment, allocator: std.mem.Allocator, io: std.Io) !void {
        var policy: fola.security.Policy = .{
            .sandbox = self.sandbox or self.safe_level >= fola.security.max_safe_level,
            .writable = self.writable,
            .safe_level = self.safe_level,
        };
        if (self.network) |rules| policy.network = .{ .rules = rules };
        if (self.root) |dir| {
            policy.root = try std.Io.Dir.cwd().realPathFileAlloc(io, dir, allocator);
            policy.read_only = try eval_mod.sandboxReadOnlyPaths(env, allocator);
        }
        env.security.set(policy);
    }
};

/// Where `fola run --profile[=PATH]` sends its report: the text report to
/// stderr, or a file whose extension picks the format (`.html`, `.folded`
/// for collapsed stacks, anything else for text).
const ProfileOutput = struct {
    path: ?[]const u8,
};

/// `vm` runs on the bytecode VM or fails; `auto` falls back to the tree
/// walker for what the compiler can't handle yet.
const Engine = enum { vm, auto, tree_walker };

fn isEngineFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--vm") or std.mem.eql(u8, arg, "--tree-walker");
}

const VmOutcome = enum { done, failed, unsupported };

/// Run the translated program `root` on the bytecode VM. A program the
/// compiler can't handle yet is `.unsupported`, untouched, for the tree
/// walker; an uncaught exception is reported as the tree walker does.
fn runOnVm(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    root: ast.Node,
    data_offset: ?usize,
    argv: []const []const u8,
    file_path: []const u8,
    lib_paths: []const []const u8,
    security_options: SecurityOptions,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    strict: bool,
) !VmOutcome {
    // The VM grows this chunk when `require` compiles another file onto it
    // (`Compiler.compileOnto`), with its own allocator. The buffers must come
    // from that same allocator, not from `gpa`, which is an arena.
    var c = fola.compiler.Compiler.init(std.heap.smp_allocator);
    defer c.deinit();
    c.compileProgram(root) catch |err| {
        if (!strict) return .unsupported;
        try stderr.print("{s}: the bytecode VM cannot compile this program ({s})\n", .{ file_path, @errorName(err) });
        try stderr.flush();
        return .failed;
    };

    c.chunk.file = file_path;
    var machine = try fola.vm.VM.init(std.heap.smp_allocator, &c.chunk, stdout);
    defer machine.deinit();
    machine.parser = loader.parseSource;
    machine.locals_parser = loader.parseWithLocals;
    machine.io = io;
    machine.lib_paths = lib_paths;
    machine.home_dir = environ.get("HOME");
    machine.program_name = file_path;
    machine.argv = argv;
    machine.environ = environ;
    machine.tmp_dir = environ.get("TMPDIR");
    machine.time_zone = environ.get("TZ");
    machine.data_offset = data_offset;
    // The policy is the tree-walker's, which runs the built-ins that touch
    // files, processes and sockets for the VM (see `vm_bridge.zig`).
    if (security_options.any()) {
        const bridge = try fola.vm_bridge.state(&machine);
        security_options.apply(bridge.env, gpa, io) catch |err| {
            try stderr.print("Error: cannot set up the sandbox: {s}\n", .{@errorName(err)});
            try stderr.flush();
            return .failed;
        };
    }
    if (machine.run()) |_| {
        try stdout.flush();
        return .done;
    } else |err| {
        try stdout.flush();
        if (err == error.UncaughtException) {
            try machine.writeUncaught(stderr, file_path);
        } else {
            try stderr.print("{s}: {s}\n", .{ file_path, @errorName(err) });
        }
        try stderr.flush();
        return .failed;
    }
}

fn isProfileFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--profile") or std.mem.startsWith(u8, arg, "--profile=");
}

/// Stop the whole-run profile and write its report.
fn finishProfile(io: std.Io, output: ProfileOutput, stderr: *std.Io.Writer) void {
    _ = fola.profiler.stop();
    const path = output.path orelse {
        stderr.writeAll("\n") catch {};
        fola.profiler.writeReport(stderr, .{}) catch {};
        stderr.flush() catch {};
        return;
    };
    var text: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
    defer text.deinit();
    fola.profiler.writeReport(&text.writer, .{ .format = .fromPath(path) }) catch {
        stderr.print("Error: out of memory writing the profile\n", .{}) catch {};
        stderr.flush() catch {};
        return;
    };
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.written() }) catch |err| {
        stderr.print("Error writing the profile to '{s}': {s}\n", .{ path, @errorName(err) }) catch {};
        stderr.flush() catch {};
        return;
    };
    stderr.print("Profile written to {s}\n", .{path}) catch {};
    stderr.flush() catch {};
}

fn pruneObjectRegistry(context: *anyopaque, heap: *fola.gc_heap.Heap) void {
    const env: *env_mod.Environment = @ptrCast(@alignCast(context));
    env.pruneObjects(heap, struct {
        fn isLive(heap_context: *anyopaque, ptr: *const anyopaque) bool {
            const h: *fola.gc_heap.Heap = @ptrCast(@alignCast(heap_context));
            return h.isAllocated(ptr);
        }
    }.isLive);
}

fn reportGcStats(heap: *fola.gc_heap.Heap, stderr: *std.Io.Writer) void {
    const stats = heap.stats;
    const mib = 1024.0 * 1024.0;
    stderr.print("gc: {d} collections, {d:.1} MiB freed, {d:.1} MiB live after the last, {d:.1} MiB peak, {d:.1} ms paused{s}\n", .{
        stats.collections,
        @as(f64, @floatFromInt(stats.bytes_freed)) / mib,
        @as(f64, @floatFromInt(stats.bytes_live)) / mib,
        @as(f64, @floatFromInt(stats.peak_bytes)) / mib,
        @as(f64, @floatFromInt(stats.pause_ns)) / 1e6,
        if (fola.gc_heap.collectionBlocked()) " (blocked by threads, FFI or extensions)" else "",
    }) catch {};
    stderr.flush() catch {};
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const build_options = @import("build_options");

test {
    _ = @import("repl.zig");
    _ = @import("build_cli.zig");
}

fn runRepl(gpa: std.mem.Allocator, source: []const u8) !std.process.RunResult {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = source });
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/input", .{tmp.sub_path});
    defer gpa.free(path);
    return std.process.run(gpa, std.testing.io, .{
        .argv = &.{ "sh", "-c", "exec \"$1\" < \"$2\"", "repl-test", build_options.fola_exe_path, path },
    });
}

test "REPL CLI: no arguments evaluates piped input and final line without newline" {
    const gpa = std.testing.allocator;
    const result = try runRepl(gpa, "x = 6\n\nx * 7");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 0), try exitCode(result.term));
    try std.testing.expectEqualStrings("=> 6\n=> 42\n", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "REPL CLI: multiline input, error recovery and incomplete EOF" {
    const gpa = std.testing.allocator;
    const result = try runRepl(gpa, "def twice(x)\n x * 2\nend\ntwice(21)\n1 + * 2\nraise \"oops\"\n9\n[1,\n");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 0), try exitCode(result.term));
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "=> 42\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, result.stdout, "=> 9\n"));
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "oops") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "(repl)") != null);
}

/// Writes `source` to a temp `.fola` file, runs it via `fola run <file>`
/// through the actual compiled executable (`build_options.fola_exe_path`),
/// and returns the resulting `std.process.RunResult` (stdout/stderr owned by
/// the caller; free with `gpa`). Used to check `Kernel#exit`/`abort`, which
/// call `std.process.exit` directly and so bypass the normal in-process
/// `eval()` return path exercised by the rest of the test suite.
fn runFolaScript(gpa: std.mem.Allocator, source: []const u8) !std.process.RunResult {
    return runFolaScriptWithArgs(gpa, source, &.{});
}

/// `runFolaScript`, passing `script_args` after the script path.
fn runFolaScriptWithArgs(gpa: std.mem.Allocator, source: []const u8, script_args: []const []const u8) !std.process.RunResult {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "script.fola", .data = source });

    // `build_options.fola_exe_path` is relative to the build root (the cwd
    // `zig build test` runs from), so the script path must be too — spawning
    // with a `cwd` override would break the exe path's own resolution.
    const script_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/script.fola", .{tmp_dir.sub_path});
    defer gpa.free(script_path);

    const argv = try std.mem.concat(gpa, []const u8, &.{ &.{ build_options.fola_exe_path, "run", script_path }, script_args });
    defer gpa.free(argv);
    return std.process.run(gpa, std.testing.io, .{ .argv = argv });
}

fn exitCode(term: std.process.Child.Term) !u8 {
    return switch (term) {
        .exited => |code| code,
        else => error.UnexpectedTermination,
    };
}

/// Run `fola run <options> <tmp_dir>/script.fola` on `source`.
fn runSandboxedScript(gpa: std.mem.Allocator, tmp_dir: *std.testing.TmpDir, options: []const []const u8, source: []const u8) !std.process.RunResult {
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "script.fola", .data = source });
    const script_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/script.fola", .{tmp_dir.sub_path});
    defer gpa.free(script_path);
    const argv = try std.mem.concat(gpa, []const u8, &.{ &.{ build_options.fola_exe_path, "run" }, options, &.{script_path} });
    defer gpa.free(argv);
    return std.process.run(gpa, std.testing.io, .{ .argv = argv });
}

test "CLI: help and version describe the installed tools" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "--help", "-h", "--version" }) |flag| {
        const result = try std.process.run(gpa, std.testing.io, .{ .argv = &.{ build_options.fola_exe_path, flag } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(@as(u8, 0), try exitCode(result.term));
        try std.testing.expectEqualStrings("", result.stderr);
        if (std.mem.eql(u8, flag, "--version")) {
            const expected = try std.fmt.allocPrint(gpa, "Fola {s} (Prism {s})\n", .{ build_options.version, prism.version() });
            defer gpa.free(expected);
            try std.testing.expectEqualStrings(expected, result.stdout);
        } else {
            try std.testing.expectEqualStrings(usage, result.stdout);
        }
    }
}

test "CLI: --sandbox prevents file deletion and network access" {
    const gpa = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "keep.txt", .data = "kept" });
    const keep = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/keep.txt", .{tmp_dir.sub_path});
    defer gpa.free(keep);
    const source = try std.mem.concat(gpa, u8, &.{
        "require 'socket'\npath = \"", keep, "\"\n",
        \\begin
        \\  File.delete(path)
        \\rescue SecurityError => e
        \\  puts e.message
        \\end
        \\begin
        \\  TCPSocket.new("127.0.0.1", 9)
        \\rescue SecurityError => e
        \\  puts e.message
        \\end
        \\puts File.read(path)
        \\File.unlink(path)
        \\
    });
    defer gpa.free(source);
    const result = try runSandboxedScript(gpa, &tmp_dir, &.{"--sandbox"}, source);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqualStrings(
        \\filesystem change denied by sandbox - File.delete
        \\network access denied by sandbox - TCPSocket.new
        \\kept
        \\
    , result.stdout);
    // The uncaught `SecurityError` ends the script with status 1.
    try std.testing.expectEqual(@as(u8, 1), try exitCode(result.term));
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "filesystem change denied by sandbox - File.unlink") != null);
    try tmp_dir.dir.access(std.testing.io, "keep.txt", .{});
}

test "CLI: --sandbox-root confines the script, which can still require from its load path" {
    const gpa = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.createDirPath(std.testing.io, "jail");
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "jail/in.txt", .data = "inside" });
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "secret.txt", .data = "outside" });
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "helper.rb", .data = "def helper\n  \"helped\"\nend\n" });
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer gpa.free(dir);
    const root_flag = try std.fmt.allocPrint(gpa, "--sandbox-root={s}/jail", .{dir});
    defer gpa.free(root_flag);
    const source = try std.mem.concat(gpa, u8, &.{
        "dir = \"", dir, "\"\n",
        \\require 'helper'
        \\puts helper
        \\puts File.read(dir + "/jail/in.txt")
        \\File.write(dir + "/jail/out.txt", "written")
        \\puts File.read(dir + "/jail/out.txt")
        \\[dir + "/secret.txt", dir + "/jail/../secret.txt"].each do |path|
        \\  begin
        \\    File.read(path)
        \\  rescue SecurityError => e
        \\    puts e.message.start_with?("path outside sandbox root")
        \\  end
        \\end
        \\
    });
    defer gpa.free(source);
    // `helper.rb` is found on the load path, outside the root.
    const result = try runSandboxedScript(gpa, &tmp_dir, &.{ "-I", dir, root_flag, "--sandbox-writable" }, source);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqualStrings(
        \\helped
        \\inside
        \\written
        \\true
        \\true
        \\
    , result.stdout);
}

test "CLI: --safe and --allow-net set the policy, and bad values are usage errors" {
    const gpa = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const source =
        \\require 'fola/sandbox'
        \\p $SAFE, Fola::Sandbox.enabled?, Fola::Sandbox.network
        \\
    ;
    const result = try runSandboxedScript(gpa, &tmp_dir, &.{ "--safe=1", "--allow-net=localhost:8080, *.example.com" }, source);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqualStrings("1\nfalse\n[\"localhost:8080\", \"*.example.com\"]\n", result.stdout);

    for ([_][]const u8{ "--safe=5", "--safe=x", "--allow-net=host:http", "--sandbox-root=" }) |flag| {
        const bad = try runSandboxedScript(gpa, &tmp_dir, &.{flag}, source);
        defer gpa.free(bad.stdout);
        defer gpa.free(bad.stderr);
        try std.testing.expect(try exitCode(bad.term) != 0);
        try std.testing.expect(std.mem.indexOf(u8, bad.stderr, "invalid option") != null);
    }
}

test "CLI: --vm runs a script on the bytecode VM and reports uncaught exceptions" {
    const gpa = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const source =
        \\def fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)
        \\puts fib(15)
        \\raise ArgumentError, "bad"
        \\
    ;
    const result = try runSandboxedScript(gpa, &tmp_dir, &.{"--vm"}, source);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqualStrings("610\n", result.stdout);
    try std.testing.expectEqual(@as(u8, 1), try exitCode(result.term));
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "bad (ArgumentError)") != null);
}

test "CLI: exit with no arguments exits 0" {
    const gpa = std.testing.allocator;
    const result = try runFolaScript(gpa, "exit\n");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 0), try exitCode(result.term));
}

test "CLI: exit(n) exits with status n" {
    const gpa = std.testing.allocator;
    const result = try runFolaScript(gpa, "exit(3)\n");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 3), try exitCode(result.term));
}

test "CLI: exit(true) exits 0 and exit(false) exits 1" {
    const gpa = std.testing.allocator;

    const result_true = try runFolaScript(gpa, "exit(true)\n");
    defer gpa.free(result_true.stdout);
    defer gpa.free(result_true.stderr);
    try std.testing.expectEqual(@as(u8, 0), try exitCode(result_true.term));

    const result_false = try runFolaScript(gpa, "exit(false)\n");
    defer gpa.free(result_false.stdout);
    defer gpa.free(result_false.stderr);
    try std.testing.expectEqual(@as(u8, 1), try exitCode(result_false.term));
}

test "CLI: abort(msg) exits 1 and writes the message" {
    const gpa = std.testing.allocator;
    const result = try runFolaScript(gpa, "abort(\"bye\")\n");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 1), try exitCode(result.term));
    try std.testing.expectEqualStrings("bye\n", result.stdout);
}

test "CLI: ARGV holds the arguments after the script path" {
    const gpa = std.testing.allocator;
    const result = try runFolaScriptWithArgs(gpa, "p ARGV\nputs ARGV.length\n", &.{ "one", "two words" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 0), try exitCode(result.term));
    try std.testing.expectEqualStrings("[\"one\", \"two words\"]\n2\n", result.stdout);
}

test "CLI: Process.exit and Process.exit! set the status" {
    const gpa = std.testing.allocator;

    const exited = try runFolaScript(gpa, "puts \"bye\"\nProcess.exit(3)\nputs \"unreachable\"\n");
    defer gpa.free(exited.stdout);
    defer gpa.free(exited.stderr);
    try std.testing.expectEqual(@as(u8, 3), try exitCode(exited.term));
    try std.testing.expectEqualStrings("bye\n", exited.stdout);

    const forced = try runFolaScript(gpa, "Process.exit!\n");
    defer gpa.free(forced.stdout);
    defer gpa.free(forced.stderr);
    try std.testing.expectEqual(@as(u8, 1), try exitCode(forced.term));
}

test "CLI: Process.fork runs a block or returns nil in the child" {
    const gpa = std.testing.allocator;
    // Unlike Ruby, `exit!` flushes what the child printed first.
    const source =
        \\puts "parent"
        \\pid = Process.fork { puts "block child"; exit 5 }
        \\Process.wait(pid)
        \\p Process.last_status.exitstatus
        \\pid = Process.fork
        \\if pid == nil
        \\  puts "plain child"
        \\  Process.exit!(4)
        \\end
        \\Process.wait(pid)
        \\p Process.last_status.exitstatus
        \\p Process.fork { raise "boom" } > 0
        \\p Process.wait2[1].exitstatus
        \\
    ;
    const result = try runFolaScript(gpa, source);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 0), try exitCode(result.term));
    try std.testing.expectEqualStrings("parent\nblock child\n5\nplain child\n4\ntrue\n1\n", result.stdout);
}

test "CLI: spawned children see ENV and print in order with the parent" {
    const gpa = std.testing.allocator;
    const source =
        \\puts "before"
        \\ENV["FOLA_CLI_VAR"] = "from ENV"
        \\Process.wait(Process.spawn("echo $FOLA_CLI_VAR"))
        \\Process.wait(Process.spawn({"FOLA_CLI_VAR" => "overridden"}, "sh", "-c", "echo $FOLA_CLI_VAR"))
        \\puts "after"
        \\
    ;
    const result = try runFolaScript(gpa, source);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 0), try exitCode(result.term));
    try std.testing.expectEqualStrings("before\nfrom ENV\noverridden\nafter\n", result.stdout);
}

test "CLI: Process.exec replaces the process, with ENV and chdir:" {
    const gpa = std.testing.allocator;
    const source =
        \\puts "before"
        \\ENV["FOLA_EXEC_VAR"] = "from ENV"
        \\trap("EXIT") { puts "not run" }
        \\Process.exec({"FOLA_EXEC_EXTRA" => "extra"}, "sh", "-c", "echo $FOLA_EXEC_VAR $FOLA_EXEC_EXTRA; pwd; exit 6", chdir: "/")
        \\puts "unreachable"
        \\
    ;
    const result = try runFolaScript(gpa, source);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 6), try exitCode(result.term));
    try std.testing.expectEqualStrings("before\nfrom ENV extra\n/\n", result.stdout);
}

test "CLI: the EXIT trap runs when the script ends, exits, or raises" {
    const gpa = std.testing.allocator;
    const Case = struct { source: []const u8, status: u8, stdout: []const u8 };
    const cases = [_]Case{
        .{ .source = "trap(\"EXIT\") { |signo| p signo }\nputs \"end\"\n", .status = 0, .stdout = "end\n0\n" },
        .{ .source = "Signal.trap(0) { puts \"bye\" }\nexit 3\n", .status = 3, .stdout = "bye\n" },
        .{ .source = "trap(:EXIT) { puts \"bye\" }\nraise \"boom\"\n", .status = 1, .stdout = "bye\n" },
        .{ .source = "trap(:EXIT) { puts \"bye\" }\nProcess.exit!(2)\n", .status = 2, .stdout = "" },
        // A signal trapped with "EXIT" ends the script, running the EXIT trap.
        .{ .source = "trap(:TERM, \"EXIT\")\ntrap(:EXIT) { puts \"cleanup\" }\nProcess.kill(:TERM, Process.pid)\nputs \"unreachable\"\n", .status = 0, .stdout = "cleanup\n" },
    };
    for (cases) |case| {
        const result = try runFolaScript(gpa, case.source);
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(case.status, try exitCode(result.term));
        try std.testing.expectEqualStrings(case.stdout, result.stdout);
    }
}

test "CLI: an ignored signal leaves the script running, and an untrapped one kills it" {
    const gpa = std.testing.allocator;
    const ignored = try runFolaScript(gpa, "trap(:TERM, \"IGNORE\")\nProcess.kill(:TERM, Process.pid)\nputs \"alive\"\n");
    defer gpa.free(ignored.stdout);
    defer gpa.free(ignored.stderr);
    try std.testing.expectEqual(@as(u8, 0), try exitCode(ignored.term));
    try std.testing.expectEqualStrings("alive\n", ignored.stdout);

    const killed = try runFolaScript(gpa, "Process.kill(:TERM, Process.pid)\nputs \"unreachable\"\n");
    defer gpa.free(killed.stdout);
    defer gpa.free(killed.stderr);
    try std.testing.expect(killed.term == .signal);
    try std.testing.expectEqualStrings("", killed.stdout);
}

test "fuzz example" {
    try std.testing.fuzz({}, testOne, .{});
}

fn testOne(context: void, smith: *std.testing.Smith) !void {
    _ = context;
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    while (!smith.eos()) switch (smith.value(enum { add_data, dup_data })) {
        .add_data => {
            const slice = try list.addManyAsSlice(gpa, smith.value(u4));
            smith.bytes(slice);
        },
        .dup_data => {
            if (list.items.len == 0) continue;
            if (list.items.len > std.math.maxInt(u32)) return error.SkipZigTest;
            const len = smith.valueRangeAtMost(u32, 1, @min(32, list.items.len));
            const off = smith.valueRangeAtMost(u32, 0, @intCast(list.items.len - len));
            try list.appendSlice(gpa, list.items[off..][0..len]);
            try std.testing.expectEqualSlices(
                u8,
                list.items[off..][0..len],
                list.items[list.items.len - len ..],
            );
        },
    };
}

test "REPL CLI: help inspection and file loading share the session" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "loaded.fola", .data = "class Loaded; end\ndef loaded_method; 42; end\n" });
    const source = try std.fmt.allocPrint(allocator, "help\nhelp String\nhelp UnknownTopic\nload \".zig-cache/tmp/{s}/loaded.fola\"\nloaded_method\ninspect [41, \"hello\\nworld\"]\nload \"/nonexistent/fola-repl-test.fola\"\n7\n", .{tmp.sub_path});
    defer allocator.free(source);
    const result = try runRepl(allocator, source);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 0), try exitCode(result.term));
    for ([_][]const u8{ "REPL commands:", "String methods:", "upcase", "No help for 'UnknownTopic'", "=> true\n", "=> 42\n", "=> [41, \"hello\\nworld\"]\n" }) |expected| {
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, expected) != null);
    }
    try std.testing.expect(std.mem.endsWith(u8, result.stdout, "=> 7\n"));
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "LoadError") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, result.stdout, 27) == null);
}

test "doc CLI: generates linked HTML and Markdown from multiple files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.fola", .data = "# See {Other}.\nclass Example\n # Fetch\n # @param [Other] key lookup\n def fetch(key = 2); end\nend\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.fola", .data = "# Another class\nclass Other; end\n" });
    const base = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(base);
    const first = try std.fs.path.join(a, &.{ base, "a.fola" });
    defer a.free(first);
    const second = try std.fs.path.join(a, &.{ base, "b.fola" });
    defer a.free(second);
    for ([_][]const u8{ "html", "markdown" }) |format| {
        const output = try std.fs.path.join(a, &.{ base, format });
        defer a.free(output);
        const result = try std.process.run(a, io, .{ .argv = &.{ build_options.fola_exe_path, "doc", "--format", format, "-o", output, "--title", "Example API", first, second } });
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        try std.testing.expectEqual(@as(u8, 0), try exitCode(result.term));
        try std.testing.expectEqualStrings("", result.stderr);
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, "3 definitions") != null);
        const html = std.mem.eql(u8, format, "html");
        const page_path = try std.fs.path.join(a, &.{ format, if (html) "index.html" else "index.md" });
        defer a.free(page_path);
        const page = try tmp.dir.readFileAlloc(io, page_path, a, .limited(100_000));
        defer a.free(page);
        try std.testing.expect(std.mem.indexOf(u8, page, "Example API") != null);
        try std.testing.expect(std.mem.indexOf(u8, page, if (html) "<a href=\"#symbol-2\">Other</a>" else "[Other](#symbol-2)") != null);
        const index_path = try std.fs.path.join(a, &.{ format, "search-index.json" });
        defer a.free(index_path);
        const index = try tmp.dir.readFileAlloc(io, index_path, a, .limited(100_000));
        defer a.free(index);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, index, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 3), parsed.value.array.items.len);
    }
}

test "doc CLI: help, usage errors, missing files and invalid source" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const cases = [_][]const []const u8{
        &.{}, &.{"--format"}, &.{ "--format", "pdf", "anything.fola" }, &.{"--unknown"}, &.{"/nonexistent/fola-doc.fola"},
    };
    for (cases) |args| {
        const argv = try std.mem.concat(a, []const u8, &.{ &.{ build_options.fola_exe_path, "doc" }, args });
        defer a.free(argv);
        const result = try std.process.run(a, io, .{ .argv = argv });
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        try std.testing.expect(try exitCode(result.term) != 0);
        try std.testing.expect(result.stderr.len != 0);
    }
    const help = try std.process.run(a, io, .{ .argv = &.{ build_options.fola_exe_path, "doc", "--help" } });
    defer a.free(help.stdout);
    defer a.free(help.stderr);
    try std.testing.expectEqual(@as(u8, 0), try exitCode(help.term));
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "Usage: fola doc") != null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.fola", .data = "class Broken\n def (\n" });
    const input = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/bad.fola", .{tmp.sub_path});
    defer a.free(input);
    const output = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/output", .{tmp.sub_path});
    defer a.free(output);
    const result = try std.process.run(a, io, .{ .argv = &.{ build_options.fola_exe_path, "doc", "-o", output, input } });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    try std.testing.expect(try exitCode(result.term) != 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "bad.fola") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, "output", .{}));
}
