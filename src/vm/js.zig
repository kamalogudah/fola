//! The JavaScript bridge behind the `JS` builtin module (`require 'js'`).
//!
//! Only the browser runtime, `fola-web.wasm` (`zig build web`), has it: its
//! root file declares `pub const fola_js_bridge = true`, and the module then
//! imports the functions below from the host's `fola_js` namespace (the
//! loader, `web/fola.mjs`, provides them). Every other build, the WASI
//! runtime included, imports nothing from JavaScript, so it still
//! instantiates on wasmtime or any other plain WASI host; there `enabled` is
//! false and the `JS` calls raise.
//!
//! JavaScript values never cross into linear memory. The host keeps them in a
//! table and hands out integer handles; the first few are fixed (see
//! `undefined_handle` and friends) and never released. Calls that can run
//! JavaScript code return a handle, or `thrown` when that code threw (the
//! exception is then fetched with `takeException`), or `unwind` when a Fola
//! callback deeper down raised an exception that has to keep propagating
//! through the JavaScript frames back into the interpreter.

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");

/// Whether this build talks to a JavaScript host.
pub const enabled = builtin.cpu.arch.isWasm() and @hasDecl(root, "fola_js_bridge") and root.fola_js_bridge;

/// An index into the host's table of JavaScript values.
pub const Handle = i32;

/// JavaScript `undefined`.
pub const undefined_handle: Handle = 0;
/// JavaScript `null`.
pub const null_handle: Handle = 1;
/// JavaScript `true`.
pub const true_handle: Handle = 2;
/// JavaScript `false`.
pub const false_handle: Handle = 3;
/// `globalThis` (`JS.global`).
pub const global_handle: Handle = 4;
/// Handles below this are fixed; `release` ignores them.
pub const first_dynamic: Handle = 5;

/// Status codes in place of a handle.
const thrown: i32 = -1;
const unwind: i32 = -2;

/// Why a bridge call failed.
pub const Error = error{
    /// No JavaScript host (not the browser runtime).
    Unavailable,
    /// The JavaScript code threw; `takeException` has the exception.
    Thrown,
    /// A Fola callback raised; the interpreter's own error is pending.
    Unwind,
    OutOfMemory,
};

/// What a value is, as far as converting it to Fola goes.
pub const Kind = enum(i32) { undefined = 0, null = 1, boolean = 2, number = 3, string = 4, object = 5 };

const host = if (enabled) struct {
    extern "fola_js" fn eval(ptr: [*]const u8, len: usize) i32;
    extern "fola_js" fn string(ptr: [*]const u8, len: usize) i32;
    extern "fola_js" fn number(value: f64) i32;
    extern "fola_js" fn array_new() i32;
    extern "fola_js" fn array_push(array: i32, item: i32) void;
    extern "fola_js" fn array_length(array: i32) i32;
    extern "fola_js" fn array_get(array: i32, index: i32) i32;
    extern "fola_js" fn object_new() i32;
    extern "fola_js" fn get(object: i32, key: i32) i32;
    extern "fola_js" fn set(object: i32, key: i32, item: i32) i32;
    extern "fola_js" fn call(function: i32, this: i32, args: i32) i32;
    extern "fola_js" fn method(object: i32, key: i32, args: i32) i32;
    extern "fola_js" fn construct(constructor: i32, args: i32) i32;
    extern "fola_js" fn function(id: i32) i32;
    extern "fola_js" fn kind(item: i32) i32;
    extern "fola_js" fn type_of(item: i32) i32;
    extern "fola_js" fn to_number(item: i32) f64;
    extern "fola_js" fn to_string(item: i32) i32;
    extern "fola_js" fn describe(item: i32) i32;
    extern "fola_js" fn string_length(item: i32) i32;
    extern "fola_js" fn string_copy(dest: [*]u8) void;
    extern "fola_js" fn strict_equal(a: i32, b: i32) i32;
    extern "fola_js" fn instance_of(item: i32, constructor: i32) i32;
    extern "fola_js" fn to_array(item: i32) i32;
    extern "fola_js" fn take_exception() i32;
    extern "fola_js" fn release(item: i32) void;
} else struct {};

fn check(status: i32) Error!Handle {
    return switch (status) {
        thrown => error.Thrown,
        unwind => error.Unwind,
        else => status,
    };
}

/// Drop the host's reference to `h`, letting JavaScript collect the value.
/// Fixed handles and calls without a host are ignored.
pub fn release(h: Handle) void {
    if (enabled and h >= first_dynamic) host.release(h);
}

/// Evaluate `source` as a JavaScript script (indirect `eval`, so in the
/// global scope).
pub fn eval(source: []const u8) Error!Handle {
    if (!enabled) return error.Unavailable;
    return check(host.eval(source.ptr, source.len));
}

/// A JavaScript string holding `text` (decoded as UTF-8).
pub fn string(text: []const u8) Error!Handle {
    if (!enabled) return error.Unavailable;
    return host.string(text.ptr, text.len);
}

/// A JavaScript number.
pub fn number(v: f64) Error!Handle {
    if (!enabled) return error.Unavailable;
    return host.number(v);
}

/// The fixed handle for `b`; needs no host.
pub fn boolean(b: bool) Handle {
    return if (b) true_handle else false_handle;
}

/// A new empty JavaScript array.
pub fn arrayNew() Error!Handle {
    if (!enabled) return error.Unavailable;
    return host.array_new();
}

/// Append `item` to `array` (the array keeps its own reference).
pub fn arrayPush(array: Handle, item: Handle) void {
    if (enabled) host.array_push(array, item);
}

/// `array.length`.
pub fn arrayLength(array: Handle) Error!usize {
    if (!enabled) return error.Unavailable;
    return @intCast(@max(0, host.array_length(array)));
}

/// `array[index]`.
pub fn arrayGet(array: Handle, index: usize) Error!Handle {
    if (!enabled) return error.Unavailable;
    return check(host.array_get(array, @intCast(index)));
}

/// A new empty JavaScript object (`{}`).
pub fn objectNew() Error!Handle {
    if (!enabled) return error.Unavailable;
    return host.object_new();
}

/// `object[key]`.
pub fn get(object: Handle, key: Handle) Error!Handle {
    if (!enabled) return error.Unavailable;
    return check(host.get(object, key));
}

/// `object[key] = item`.
pub fn set(object: Handle, key: Handle, item: Handle) Error!void {
    if (!enabled) return error.Unavailable;
    _ = try check(host.set(object, key, item));
}

/// `function.apply(this, args)`, `args` being a JavaScript array.
pub fn call(func: Handle, this: Handle, args: Handle) Error!Handle {
    if (!enabled) return error.Unavailable;
    return check(host.call(func, this, args));
}

/// `object[key](...args)`.
pub fn method(object: Handle, key: Handle, args: Handle) Error!Handle {
    if (!enabled) return error.Unavailable;
    return check(host.method(object, key, args));
}

/// `new constructor(...args)`.
pub fn construct(constructor: Handle, args: Handle) Error!Handle {
    if (!enabled) return error.Unavailable;
    return check(host.construct(constructor, args));
}

/// A JavaScript function that calls back into the interpreter with
/// callback `id` (the runtime's `fola_js_callback` export).
pub fn function(id: u32) Error!Handle {
    if (!enabled) return error.Unavailable;
    return host.function(@intCast(id));
}

/// How the bridge classifies `h`, to decide its Fola representation
/// (`.undefined` without a host).
pub fn kind(h: Handle) Kind {
    if (!enabled) return .undefined;
    return @enumFromInt(host.kind(h));
}

/// `typeof item`, as a string handle.
pub fn typeOf(h: Handle) Error!Handle {
    if (!enabled) return error.Unavailable;
    return host.type_of(h);
}

/// `Number(h)` (NaN without a host).
pub fn toNumber(h: Handle) f64 {
    if (!enabled) return std.math.nan(f64);
    return host.to_number(h);
}

/// `String(item)`, as a string handle.
pub fn toString(h: Handle) Error!Handle {
    if (!enabled) return error.Unavailable;
    return check(host.to_string(h));
}

/// A short, inspect-style description of `item`, as a string handle.
pub fn describe(h: Handle) Error!Handle {
    if (!enabled) return error.Unavailable;
    return host.describe(h);
}

/// `Array.from(item)`.
pub fn toArray(h: Handle) Error!Handle {
    if (!enabled) return error.Unavailable;
    return check(host.to_array(h));
}

/// `a === b` (false without a host).
pub fn strictEqual(a: Handle, b: Handle) bool {
    return enabled and host.strict_equal(a, b) != 0;
}

/// `h instanceof constructor`; `Thrown` if `constructor` isn't callable.
pub fn instanceOf(h: Handle, constructor: Handle) Error!bool {
    if (!enabled) return error.Unavailable;
    return (try check(host.instance_of(h, constructor))) != 0;
}

/// The exception the last `Thrown` call threw.
pub fn takeException() Handle {
    if (!enabled) return undefined_handle;
    return host.take_exception();
}

/// The UTF-8 text of string handle `h`, which is released.
pub fn readString(allocator: std.mem.Allocator, h: Handle) Error![]u8 {
    if (!enabled) return error.Unavailable;
    defer release(h);
    // `get` on `length` would count UTF-16 units; the host encodes the
    // string, reports its byte length, and copies that encoding out next.
    const len: usize = @intCast(host.string_length(h));
    const bytes = allocator.alloc(u8, @intCast(len)) catch return error.OutOfMemory;
    host.string_copy(bytes.ptr);
    return bytes;
}

/// `String(h)` as UTF-8 text.
pub fn stringify(allocator: std.mem.Allocator, h: Handle) Error![]u8 {
    return readString(allocator, try toString(h));
}

//------------------------------------------------------------------------------
// Interpreter state for callbacks
//------------------------------------------------------------------------------

/// What a callback from JavaScript needs to run Fola code: set by the
/// runtime before it evaluates the program, and kept after it returns so
/// event handlers keep working.
pub const Session = struct {
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    /// Report an exception that escaped a callback nothing in Fola called
    /// (an event handler, a timer), the way the runtime reports one that
    /// escaped the program.
    report: *const fn (err: anyerror) void,
};

/// The current session; null until the runtime starts a program.
pub var session: ?Session = null;

/// Whether Fola code is running further up the stack. A callback that
/// raises inside such a call unwinds back to it; one that raises from the
/// event loop is reported and the page carries on.
pub var active: bool = false;

test "JS bridge is off outside the browser runtime" {
    try std.testing.expect(!enabled);
    try std.testing.expectError(error.Unavailable, eval("1"));
    try std.testing.expectEqual(Kind.undefined, kind(global_handle));
    release(global_handle);
}
