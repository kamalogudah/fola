//! Ruby exceptions for the runtime failures both execution engines (the
//! tree-walker in `eval.zig` and the bytecode VM in `vm.zig`) detect
//! themselves, so each raises the same exception class with the same
//! message for them, and reports an exception nobody rescued the same way.
//!
//! - `forError` maps a failure an engine reports as a Zig error
//!   (`error.DivisionByZero`, `error.TypeMismatch`, ...) to the core
//!   exception class and message to raise for it, when the engine doesn't
//!   know anything more specific at the point of failure.
//! - `noMethodMessage` and `args.arityMessage` (in `args.zig`) are the
//!   specific messages for a missing method and a wrong argument count,
//!   which both engines build where the call fails.
//! - `stackExhausted` is the native-stack guard behind `SystemStackError`:
//!   both engines recurse in Zig when Ruby code recurses (the tree-walker on
//!   every call, the VM when a built-in runs a block), so deep recursion
//!   must stop before the thread's stack runs out.
//! - `writeReport` writes an exception the way `fola run` reports an
//!   uncaught one, which is also what `Exception#full_message` returns.

const std = @import("std");
const builtin = @import("builtin");
const value = @import("value");

const Value = value.Value;

/// A core exception class (by name) and the message to raise it with.
pub const Raise = struct {
    class: []const u8,
    message: []const u8,
};

/// `SystemStackError`'s message, as in Ruby.
pub const stack_level_too_deep = "stack level too deep";

/// The exception to raise for a runtime failure an engine reports as the
/// Zig error `err`, or `null` for errors that aren't Ruby exceptions
/// (`OutOfMemory`, control flow such as `error.Return`, an exception
/// already being raised, ...).
pub fn forError(err: anyerror) ?Raise {
    return switch (err) {
        error.DivisionByZero => .{ .class = "ZeroDivisionError", .message = "divided by 0" },
        error.TypeMismatch => .{ .class = "TypeError", .message = "type mismatch" },
        error.UnknownMethod => .{ .class = "NoMethodError", .message = "undefined method" },
        error.UndefinedVariable => .{ .class = "NameError", .message = "undefined local variable" },
        error.UndefinedConstant => .{ .class = "NameError", .message = "uninitialized constant" },
        error.ArgumentError, error.ArityMismatch => .{ .class = "ArgumentError", .message = "wrong number of arguments" },
        error.MissingKeyword => .{ .class = "ArgumentError", .message = "missing keyword" },
        error.UnknownKeyword => .{ .class = "ArgumentError", .message = "unknown keyword" },
        error.IndexError => .{ .class = "IndexError", .message = "index out of bounds" },
        error.KeyError => .{ .class = "KeyError", .message = "key not found" },
        error.NoBlockGiven => .{ .class = "LocalJumpError", .message = "no block given (yield)" },
        error.SystemStackError => .{ .class = "SystemStackError", .message = stack_level_too_deep },
        else => null,
    };
}

/// How a `NoMethodError` message names the receiver, as Ruby 3.4 does:
/// `nil`, `true` and `false` by value, a class or module by name, the
/// top-level object as `main`, and anything else as `an instance of C`.
pub const Receiver = union(enum) {
    /// The top-level object (a receiver-less call outside any method).
    main,
    value: Value,

    /// Writes how a message names the receiver (`{f}`).
    pub fn format(receiver: Receiver, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const v = switch (receiver) {
            .main => return writer.writeAll("main"),
            .value => |v| v,
        };
        switch (v) {
            .nil => try writer.writeAll("nil"),
            .boolean => |b| try writer.writeAll(if (b) "true" else "false"),
            .class => |c| try writer.print("{s} {s}", .{ if (c.is_module) "module" else "class", c.name }),
            else => try writer.print("an instance of {s}", .{v.typeName()}),
        }
    }
};

/// `undefined method 'name' for <receiver>` (see `Receiver`).
pub fn noMethodMessage(allocator: std.mem.Allocator, method: []const u8, receiver: Receiver) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "undefined method '{s}' for {f}", .{ method, receiver });
}

/// `super: no superclass method 'name' for <receiver>`: a `super` in
/// method `name` with no method of that name above it.
pub fn superMessage(allocator: std.mem.Allocator, method: []const u8, receiver: Receiver) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "super: no superclass method '{s}' for {f}", .{ method, receiver });
}

/// `uninitialized constant Name`, or `uninitialized constant Scope::Name`
/// for a constant looked up in a class or module.
pub fn uninitializedConstantMessage(allocator: std.mem.Allocator, scope: ?[]const u8, name: []const u8) error{OutOfMemory}![]u8 {
    if (scope) |s| return std.fmt.allocPrint(allocator, "uninitialized constant {s}::{s}", .{ s, name });
    return std.fmt.allocPrint(allocator, "uninitialized constant {s}", .{name});
}

/// Writes `message` with its class, then one `from` line per backtrace
/// entry: how `fola run` reports an exception nobody rescued, and what
/// `Exception#full_message` returns.
///
///     script.rb: something broke (RuntimeError)
///         from script.rb:3:in `fetch'
pub fn writeReport(writer: *std.Io.Writer, path: []const u8, message: []const u8, class_name: []const u8, backtrace: []const Value) std.Io.Writer.Error!void {
    try writer.print("{s}: {s} ({s})\n", .{ path, message, class_name });
    for (backtrace) |entry| if (entry == .string) try writer.print("\tfrom {s}\n", .{entry.string});
}

/// The text `writeReport` writes for `exception` (an exception object):
/// its `@message` (or its class name) and its `@backtrace`.
pub fn writeExceptionReport(writer: *std.Io.Writer, path: []const u8, exception: Value) std.Io.Writer.Error!void {
    const obj = switch (exception) {
        .object => |o| o,
        else => return writer.print("{s}: unhandled exception\n", .{path}),
    };
    const message = if (obj.ivars.get("@message")) |m| switch (m) {
        .string => |s| s,
        else => obj.class.name,
    } else obj.class.name;
    const trace: []const Value = if (obj.ivars.get("@backtrace")) |t| switch (t) {
        .array => |list| list.items,
        else => &.{},
    } else &.{};
    try writeReport(writer, path, message, obj.class.name, trace);
}

/// `writeExceptionReport` into a new string owned by `allocator`.
pub fn fullMessage(allocator: std.mem.Allocator, path: []const u8, exception: Value) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    writeExceptionReport(&out.writer, path, exception) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

// -- Native stack guard -------------------------------------------------------

/// The highest stack address `stackExhausted` has seen on this thread: a
/// stand-in for where the thread's stack starts (stacks grow down on every
/// platform Fola runs on).
threadlocal var stack_base: usize = 0;
/// How much of this thread's stack Ruby code may use before
/// `stackExhausted` reports it full. `0` until first computed.
threadlocal var stack_budget: usize = 0;

/// Whether the current thread has used so much of its native stack that
/// one more Ruby-level call could overflow it. Both engines check this on
/// every call that recurses in Zig, and raise `SystemStackError` instead of
/// crashing. The budget leaves a quarter of the stack (at least 256 KiB)
/// free for unwinding to a `rescue` and running it.
pub fn stackExhausted() bool {
    const here = @frameAddress();
    if (here == 0) return false;
    if (here > stack_base) stack_base = here;
    if (stack_budget == 0) {
        const size = threadStackSize();
        stack_budget = size - @max(size / 4, @min(size / 2, 256 * 1024));
    }
    return stack_base - here > stack_budget;
}

/// Let this thread's stack be `size` bytes for `stackExhausted`, for a
/// thread started with an explicit stack size.
pub fn setThreadStackSize(size: usize) void {
    stack_budget = size - @max(size / 4, @min(size / 2, 256 * 1024));
}

/// The calling thread's stack size: the process's stack limit where the
/// OS reports one, else a conservative 1 MiB.
fn threadStackSize() usize {
    const fallback = 1024 * 1024;
    switch (builtin.os.tag) {
        .linux, .macos, .freebsd, .netbsd, .openbsd => {
            const limit = std.posix.getrlimit(.STACK) catch return fallback;
            // Unlimited (or absurd) limits: assume Linux's usual 8 MiB.
            if (limit.cur == 0 or limit.cur > 1 << 32) return 8 * 1024 * 1024;
            return @intCast(limit.cur);
        },
        else => return fallback,
    }
}

// -- Tests --------------------------------------------------------------------

const testing = std.testing;

test "forError maps runtime failures to core exception classes" {
    try testing.expectEqualStrings("ZeroDivisionError", forError(error.DivisionByZero).?.class);
    try testing.expectEqualStrings("divided by 0", forError(error.DivisionByZero).?.message);
    try testing.expectEqualStrings("ArgumentError", forError(error.ArityMismatch).?.class);
    try testing.expectEqualStrings("SystemStackError", forError(error.SystemStackError).?.class);
    try testing.expect(forError(error.OutOfMemory) == null);
}

test "noMethodMessage names the receiver as Ruby does" {
    const a = testing.allocator;
    const cases = .{
        .{ Receiver{ .value = .nil }, "undefined method 'foo' for nil" },
        .{ Receiver{ .value = .{ .boolean = true } }, "undefined method 'foo' for true" },
        .{ Receiver{ .value = .{ .integer = 1 } }, "undefined method 'foo' for an instance of Integer" },
        .{ Receiver.main, "undefined method 'foo' for main" },
    };
    inline for (cases) |case| {
        const message = try noMethodMessage(a, "foo", case[0]);
        defer a.free(message);
        try testing.expectEqualStrings(case[1], message);
    }
}

test "writeReport writes the message, class and backtrace" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeReport(&out.writer, "x.rb", "boom", "RuntimeError", &.{.{ .string = "x.rb:2:in `f'" }});
    try testing.expectEqualStrings("x.rb: boom (RuntimeError)\n\tfrom x.rb:2:in `f'\n", out.written());
}

test "stackExhausted is false near the top of the stack" {
    try testing.expect(!stackExhausted());
}
