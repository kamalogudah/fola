const std = @import("std");
const fola = @import("fola");

pub fn run(init: std.process.Init, a: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer, errout: *std.Io.Writer) !void {
    var env = fola.env.Environment.init(a, null);
    defer env.deinit();
    env.io = init.io;
    env.environ = init.environ_map;
    env.lib_paths = &.{"."};
    fola.loader.install(&env);
    _ = try fola.spec.state(&env, a);
    var files: std.ArrayList([]const u8) = .empty;
    var color = init.environ_map.get("NO_COLOR") == null;
    var mspec = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try out.writeAll("Usage: fola spec [--no-color] [--coverage] [--mspec] [FILE|DIRECTORY ...]\nDefaults to spec/**/*_spec.fola. --mspec runs ruby/spec files (*_spec.rb) with the MSpec shim.\n");
            try out.flush();
            return;
        }
        if (std.mem.eql(u8, arg, "--coverage")) {
            env.spec_state.?.coverage = true;
            fola.spec.coverage_enabled = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--mspec")) {
            mspec = true;
            fola.spec.passthrough = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-color")) {
            color = false;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) return error.InvalidUsage;
        if (std.mem.endsWith(u8, arg, ".fola") or std.mem.endsWith(u8, arg, ".rb")) {
            try files.append(a, arg);
        } else {
            const pattern = try std.fmt.allocPrint(a, "{s}/**/*_spec.{s}", .{ std.mem.trimEnd(u8, arg, "/"), if (mspec) "rb" else "fola" });
            const found = try fola.dir.glob(init.io, a, pattern, .{});
            if (found.len == 0) return error.NoSpecFiles;
            try files.appendSlice(a, found);
        }
    }
    if (files.items.len == 0) try files.appendSlice(a, try fola.dir.glob(init.io, a, "spec/**/*_spec.fola", .{}));
    std.mem.sort([]const u8, files.items, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.less);
    if (mspec) return runMspec(init, a, &env, files.items, out, errout);
    var previous: ?[]const u8 = null;
    for (files.items) |path| {
        if (previous) |p| if (std.mem.eql(u8, p, path)) continue;
        previous = path;
        const source = try std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(10 * 1024 * 1024));
        const parsed = switch (try env.source_parser.?(a, path, source)) {
            .parsed => |p| p,
            .syntax_error => |message| {
                try errout.print("{s}: {s}\n", .{ path, message });
                try errout.flush();
                return error.InvalidSource;
            },
        };
        try env.parsed_sources.append(a, parsed);
        const scope = try fola.env.Environment.create(a, &env);
        defer scope.release();
        scope.active_path = path;
        env.active_path = path;
        try fola.spec.registerSource(parsed.root, path, &env);
        _ = fola.eval.eval(parsed.root, scope, a, out) catch |err| {
            try errout.print("{s}: {s}\n", .{ path, @errorName(err) });
            try errout.flush();
            return err;
        };
    }
    const result = try fola.spec.run(&env, a, out, color);
    try fola.spec.reportCoverage(&env, out);
    try out.flush();
    if (result.failures != 0) std.process.exit(1);
}

/// The message of the last syntax error `loadSource` hit.
var syntax_message: []const u8 = "";

const mspec_shim = @embedFile("mspec/shim.rb");

/// Load `source` (named `path`) into the root scope. Errors are returned to
/// the caller after being reported on `errout`.
fn loadSource(env: *fola.env.Environment, a: std.mem.Allocator, path: []const u8, source: []const u8, out: *std.Io.Writer) !void {
    const parsed = switch (try env.source_parser.?(a, path, source)) {
        .parsed => |p| p,
        .syntax_error => |message| {
            syntax_message = message;
            return error.InvalidSource;
        },
    };
    try env.parsed_sources.append(a, parsed);
    env.active_path = path;
    _ = try fola.eval.eval(parsed.root, env, a, out);
}

/// `fola spec --mspec`: run ruby/spec files against the MSpec shim. One
/// `MSPEC-RESULT file passed=N failed=N errored=N` line per file, followed by
/// a line per failure; a file that doesn't load prints `MSPEC-LOADERROR`.
fn runMspec(init: std.process.Init, a: std.mem.Allocator, env: *fola.env.Environment, files: []const []const u8, out: *std.Io.Writer, errout: *std.Io.Writer) !void {
    _ = errout;
    try loadSource(env, a, "(mspec shim)", mspec_shim, out);
    var broken: usize = 0;
    for (files) |path| {
        const source = std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(10 * 1024 * 1024)) catch |err| {
            try out.print("MSPEC-LOADERROR {s} :: {s}\n", .{ path, @errorName(err) });
            broken += 1;
            continue;
        };
        loadSource(env, a, path, source, out) catch |err| {
            try out.print("MSPEC-LOADERROR {s} :: {s}\n", .{ path, try errorDetail(env, a, err) });
            broken += 1;
            continue;
        };
        for (fola.spec.load_warnings.items) |warning| {
            const flat = try a.dupe(u8, warning);
            for (flat) |*c| if (c.* == '\n') {
                c.* = ' ';
            };
            try out.print("MSPEC-LOADWARN {s} :: {s}\n", .{ path, flat });
        }
        fola.spec.load_warnings.clearRetainingCapacity();
        const call = try std.fmt.allocPrint(a, "MSpecRunner.run({f})\n", .{std.json.fmt(path, .{})});
        loadSource(env, a, "(mspec runner)", call, out) catch |err| {
            try out.print("MSPEC-LOADERROR {s} :: runner {s}\n", .{ path, try errorDetail(env, a, err) });
            broken += 1;
        };
    }
    try out.flush();
}

/// `err`'s name, with the message of the language exception behind a
/// `RaisedException`, on one line.
fn errorDetail(env: *fola.env.Environment, a: std.mem.Allocator, err: anyerror) ![]const u8 {
    if (err == error.InvalidSource) {
        const flat = try a.dupe(u8, syntax_message);
        for (flat) |*c| if (c.* == '\n') {
            c.* = ' ';
        };
        return std.fmt.allocPrint(a, "SyntaxError: {s}", .{flat});
    }
    if (err != error.RaisedException) return @errorName(err);
    const exception = env.root().current_exception;
    if (exception != .object) return @errorName(err);
    const class_name = exception.object.class.name;
    const message = if (exception.object.ivars.get("@message")) |m| (if (m == .string) m.string else "") else "";
    const flat = try a.dupe(u8, message);
    for (flat) |*c| if (c.* == '\n') {
        c.* = ' ';
    };
    return std.fmt.allocPrint(a, "{s}: {s}", .{ class_name, flat });
}
