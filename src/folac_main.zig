//! `folac`: the Fola compiler, which turns a script into a standalone
//! executable (or WebAssembly module). It is `fola build`, defaulting to
//! the machine it runs on; see `build_cli.zig`.
const std = @import("std");
const build_cli = @import("build_cli.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .initStreaming(.stderr(), init.io, &stderr_buffer);
    const args = try init.minimal.args.toSlice(gpa);
    // Every failure has been reported by the time it gets here.
    build_cli.runAs(.folac, init, gpa, args[1..], &stdout_writer.interface, &stderr_writer.interface) catch std.process.exit(1);
}
