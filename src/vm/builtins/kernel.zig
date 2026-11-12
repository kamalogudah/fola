//! `Kernel` output (`puts`, `print`, `p`) and the methods of `nil`, `true`
//! and `false` (see `../builtins.zig`). Output goes to the engine
//! context's `writer`, formatted by `format.zig` with the context's
//! `format_hooks`.

const std = @import("std");
const value = @import("value");
const b = @import("../builtins.zig");
const format = @import("format.zig");

const Value = value.Value;
const Closure = value.Closure;

/// `puts`/`print`: each argument's `to_s`, followed by a newline for
/// `puts`; a bare `puts` writes just the newline.
pub fn puts(cx: anytype, args: []const Value, newline: bool) !Value {
    if (args.len == 0) {
        if (newline) cx.writer.writeAll("\n") catch return error.WriteFailed;
        return .{ .nil = {} };
    }
    for (args) |arg| {
        try writeValue(cx, arg, .to_s);
        if (newline) cx.writer.writeAll("\n") catch return error.WriteFailed;
    }
    return .{ .nil = {} };
}

/// `p`: each argument's `inspect` on its own line. Evaluates to `nil`
/// with no arguments, the argument with one, and an Array of them with
/// more.
pub fn p(cx: anytype, args: []const Value) !Value {
    for (args) |arg| {
        try writeValue(cx, arg, .inspect);
        cx.writer.writeAll("\n") catch return error.WriteFailed;
    }
    return switch (args.len) {
        0 => .{ .nil = {} },
        1 => args[0],
        else => b.arrayOf(cx, args),
    };
}

/// Write `val` to the context's output.
fn writeValue(cx: anytype, val: Value, mode: format.Mode) !void {
    const Cx = @TypeOf(cx.*);
    format.write(cx.writer, cx.allocator, val, mode, Cx.format_hooks) catch |err| return switch (err) {
        error.WriteFailed => error.WriteFailed,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// `val`'s `to_s` or `inspect` text, as an engine-owned String.
pub fn text(cx: anytype, val: Value, mode: format.Mode) !Value {
    const Cx = @TypeOf(cx.*);
    const buf = try format.allocPrint(cx.allocator, val, mode, Cx.format_hooks);
    return .{ .string = try cx.ownString(buf) };
}

/// `nil`'s methods, for engine context `Cx`.
pub fn Nil(comptime Cx: type) type {
    return struct {
        const E = Cx.Error;

        /// Method name -> implementation.
        pub const table = b.Table(Cx, .{
            .{ "to_s", toS },
            .{ "inspect", inspect },
            .{ "to_a", toA },
            .{ "to_h", toH },
            .{ "to_i", toI },
            .{ "to_f", toF },
            .{ "&", logicalAnd },
            .{ "|", logicalOr },
            .{ "^", logicalOr },
        });

        fn toS(_: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .string = "" };
        }

        fn inspect(_: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .string = "nil" };
        }

        fn toA(cx: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .array = try b.newArray(cx) };
        }

        fn toH(cx: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .hash = try b.newHash(cx) };
        }

        fn toI(_: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .integer = 0 };
        }

        fn toF(_: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .float = 0 };
        }

        fn logicalAnd(_: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            return .{ .boolean = false };
        }

        fn logicalOr(_: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            return .{ .boolean = args[0].isTruthy() };
        }
    };
}

/// The methods of `true` and `false`, for engine context `Cx`.
pub fn Boolean(comptime Cx: type) type {
    return struct {
        const E = Cx.Error;

        /// Method name -> implementation.
        pub const table = b.Table(Cx, .{
            .{ "to_s", toS },
            .{ "inspect", toS },
            .{ "&", logicalAnd },
            .{ "|", logicalOr },
            .{ "^", logicalXor },
        });

        fn toS(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .string = if (recv.boolean) "true" else "false" };
        }

        fn logicalAnd(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            return .{ .boolean = recv.boolean and args[0].isTruthy() };
        }

        fn logicalOr(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            return .{ .boolean = recv.boolean or args[0].isTruthy() };
        }

        fn logicalXor(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            return .{ .boolean = recv.boolean != args[0].isTruthy() };
        }
    };
}
