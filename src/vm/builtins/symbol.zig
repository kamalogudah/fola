//! Symbol built-in methods (see `../builtins.zig`).

const std = @import("std");
const value = @import("value");
const b = @import("../builtins.zig");

const Value = value.Value;
const Closure = value.Closure;

/// Symbol methods, for engine context `Cx`.
pub fn Symbol(comptime Cx: type) type {
    return struct {
        const E = Cx.Error;

        /// Method name -> implementation.
        pub const table = b.Table(Cx, .{
            .{ "to_s", toS },
            .{ "to_str", toS },
            .{ "name", toS },
            .{ "id2name", toS },
            .{ "to_sym", toSym },
            .{ "intern", toSym },
            .{ "inspect", inspect },
            .{ "length", length },
            .{ "size", length },
            .{ "<=>", cmp },
        });

        fn toS(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .string = recv.symbol };
        }

        fn toSym(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return recv;
        }

        fn inspect(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return b.printString(cx, ":{s}", .{recv.symbol});
        }

        fn length(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const n = std.unicode.utf8CountCodepoints(recv.symbol) catch recv.symbol.len;
            return .{ .integer = @intCast(n) };
        }

        fn cmp(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            if (args[0] != .symbol) return .{ .nil = {} };
            return .{ .integer = switch (std.mem.order(u8, recv.symbol, args[0].symbol)) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            } };
        }
    };
}
