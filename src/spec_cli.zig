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
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try out.writeAll("Usage: fola spec [--no-color] [--coverage] [FILE|DIRECTORY ...]\nDefaults to spec/**/*_spec.fola.\n");
            try out.flush();
            return;
        }
        if (std.mem.eql(u8, arg, "--coverage")) {
            env.spec_state.?.coverage = true;
            fola.spec.coverage_enabled = true;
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
            const pattern = try std.fmt.allocPrint(a, "{s}/**/*_spec.fola", .{std.mem.trimEnd(u8, arg, "/")});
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
