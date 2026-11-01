const std = @import("std");

pub fn run(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len == 1 and std.mem.eql(u8, args[0], "--help")) {
        try stdout.writeAll("Usage: fola extension build SOURCE.zig -o LIBRARY [--zig PATH] [--sdk PATH]\nCompiles a native shared library using the installed fola_ext Zig SDK.\n");
        try stdout.flush();
        return;
    }
    if (args.len < 4 or !std.mem.eql(u8, args[0], "build")) return error.InvalidUsage;
    const source = args[1];
    var output: ?[]const u8 = null;
    var zig: []const u8 = "zig";
    const executable = try std.process.executablePathAlloc(init.io, allocator);
    defer allocator.free(executable);
    const default_sdk = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(executable).?, "fola_ext.zig" });
    defer allocator.free(default_sdk);
    var sdk: []const u8 = default_sdk;
    var i: usize = 2;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return error.InvalidUsage;
        if (std.mem.eql(u8, args[i], "-o")) {
            output = args[i + 1];
        } else if (std.mem.eql(u8, args[i], "--zig")) {
            zig = args[i + 1];
        } else if (std.mem.eql(u8, args[i], "--sdk")) {
            sdk = args[i + 1];
        } else return error.InvalidUsage;
    }
    const emit = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{output orelse return error.InvalidUsage});
    defer allocator.free(emit);
    const root = try std.fmt.allocPrint(allocator, "-Mroot={s}", .{source});
    defer allocator.free(root);
    const module = try std.fmt.allocPrint(allocator, "-Mfola_ext={s}", .{sdk});
    defer allocator.free(module);
    const result = try std.process.run(allocator, init.io, .{
        .argv = &.{ zig, "build-lib", "-dynamic", "-lc", "-OReleaseSafe", "--dep", "fola_ext", root, module, emit },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try stdout.writeAll(result.stdout);
    try stderr.writeAll(result.stderr);
    try stdout.flush();
    try stderr.flush();
    switch (result.term) {
        .exited => |code| if (code != 0) return error.ExtensionCompilationFailed,
        else => return error.ExtensionCompilationFailed,
    }
}
