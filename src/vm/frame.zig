//! Call frame representation for the Fola VM.
//!
//! A `CallFrame` is pushed onto the VM's frame stack for every method/block
//! invocation. Its `bp` (base pointer) marks where that call's locals begin
//! within the shared operand stack (see `vm.zig`), so nested calls each get
//! an isolated local-variable window without needing a separate locals
//! array per call.

const std = @import("std");
const value = @import("value");

const Value = value.Value;

/// A frame that a block running on another thread was written in, kept for
/// that block (`Thread.new { ... }`): the block reads and writes the frame's
/// locals, and may outlive the frame. While the frame runs, its locals are
/// still on its thread's operand stack (`state`, a `vm.ThreadState`, is that
/// thread's saved state, current whenever the block runs, since only one
/// thread runs at a time); when it returns, the VM moves them into `locals`
/// (see `VM.detachFrames`), where the block goes on finding them.
pub const Env = struct {
    /// The frame, as it was when the block was written there: `self`, the
    /// method it was running (for `super` and constants), and so on.
    frame: CallFrame,
    /// The frame's own `env_frame`/`captured_env` scope, if it's a block.
    parent: ?*Env = null,
    /// The frame's index in its thread's frame stack, and that thread's
    /// state, while it still runs; `null` once it has returned.
    index: usize = 0,
    state: ?*anyopaque = null,
    /// The frame's locals, after it has returned.
    locals: []Value = &.{},
};

/// One activation on the VM's frame stack: a method call, a block invocation,
/// or the top-level script.
pub const CallFrame = struct {
    /// The function being executed by this frame. `null` for the top-level
    /// (script) frame, which has no enclosing `UserFunction`.
    function: ?*value.UserFunction = null,
    /// Instruction pointer: this frame's offset into its function's
    /// bytecode. Saved/restored across nested calls by `vm.pushFrame`/`popFrame`.
    ip: usize = 0,
    /// Base pointer: the operand-stack index where this frame's local
    /// variable slots begin. `push_local`/`set_local` operands are added to
    /// this to find the local's absolute stack slot.
    bp: usize,
    /// The block (if any) passed to this call, available to `yield`.
    block: ?*value.Closure = null,
    /// Set when this frame is a block body invoked via `yield` (as opposed
    /// to a method call or the top-level frame): the closure it's
    /// executing. Distinguishes `return_block`'s target from `return_op`'s
    /// — a block frame must resume its yielding caller, never terminate
    /// `VM.run()` the way returning from the top-level frame does.
    closure: ?*value.Closure = null,
    /// Index (into the VM's frame stack) of the frame that created `block`,
    /// i.e. the one running the call that passed it. Lets `yield` run the
    /// block with that frame's `self` and block, and with
    /// `push_upvalue`/`set_upvalue` reaching that frame's locals. `null`
    /// for a block handed to a frame built directly (not via a call).
    block_env: ?usize = null,
    /// For a block frame started by `yield`: index of the frame the block
    /// was created in (its lexically enclosing scope). Followed by
    /// `push_upvalue`/`set_upvalue`, one hop per level of `depth`.
    env_frame: ?usize = null,
    /// For the body of a thread, fiber or Ractor: the frame its block was
    /// written in, which belongs to the thread that started this one (so
    /// `env_frame` is `null`). See `Env`.
    captured_env: ?*Env = null,
    /// The method receiver (`self`) for this call.
    self: Value = .{ .nil = {} },
    /// Set on an `initialize` frame started by the `new` builtin:
    /// `return_op` then hands back `self` (the new instance) instead of
    /// whatever `initialize`'s body evaluated to, as `Foo.new` does in Ruby.
    return_self: bool = false,
    /// Parameters with a default that this call didn't supply: bit `i` is
    /// set for `function.params[i]` (see `args.bind`). Read by
    /// `jump_if_arg_given` in the method's prologue.
    missing_args: u64 = 0,
    /// Code offset of the `call`/`call_method`/`call_method_block`
    /// instruction that started this frame: a method call, or a block run
    /// by `blk.call` or by a built-in such as `each`. A backtrace has one
    /// entry for each such frame, at that call's line, named after the
    /// method it called. `null` for frames no call started (the top
    /// level, `yield`, `super`, a class body), which, as on the
    /// tree-walker, have no entry of their own.
    call_ip: ?usize = null,
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

test "CallFrame: defaults leave function/block unset and self nil" {
    const frame = CallFrame{ .bp = 0 };
    try std.testing.expectEqual(@as(?*value.UserFunction, null), frame.function);
    try std.testing.expectEqual(@as(?*value.Closure, null), frame.block);
    try std.testing.expect(frame.self == .nil);
    try std.testing.expectEqual(@as(usize, 0), frame.bp);
    try std.testing.expectEqual(@as(usize, 0), frame.ip);
}

test "CallFrame: fields round-trip" {
    var func = value.UserFunction{ .name = "f", .params = &.{}, .body = undefined };
    const frame = CallFrame{ .function = &func, .ip = 12, .bp = 4, .self = .{ .integer = 7 } };
    try std.testing.expectEqual(&func, frame.function.?);
    try std.testing.expectEqual(@as(usize, 12), frame.ip);
    try std.testing.expectEqual(@as(usize, 4), frame.bp);
    try std.testing.expectEqual(@as(i64, 7), frame.self.integer);
}
