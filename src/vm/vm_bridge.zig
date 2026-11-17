//! The bytecode VM's access to the tree-walker's built-in methods: the
//! Array, Hash, String, Range and Object methods, `ENV`, `ARGV`, `DATA`,
//! `Math`, `Time`, `File`, and the `Kernel` functions.
//!
//! Those are written against the tree-walker's `Environment` and syntax
//! tree (`eval.zig`), so the VM runs one by giving `eval.bridgeCall` the
//! receiver, the arguments (already evaluated) and its block, in a scope of
//! its own (`State.env`). The tree-walker then runs the built-in as it
//! would for its own call. Whatever it meets that the VM compiled — a block
//! it yields to, a user method it calls (`to_s`, `<=>`, `each`) — it hands
//! back through `eval.vm_bridge`, which runs it on the VM (`call_closure`,
//! `call_function` below).
//!
//! An error from code run that way can't be an `eval.EvalError`, so it is
//! kept in `State.pending` while the tree-walker unwinds with
//! `error.RaisedException`, and the VM re-raises it when `call` gets control
//! back. An exception the tree-walker raises itself is an object of a
//! VM class (the VM's core classes are registered with the scope, so both
//! use the same ones), and is raised in the VM as is.

const std = @import("std");
const value = @import("value");
const vm_mod = @import("vm.zig");
const eval = @import("eval.zig");
const env_mod = @import("env.zig");
const processes = @import("process.zig");

const VM = vm_mod.VM;
const Error = vm_mod.Error;
const Value = value.Value;

/// What the VM keeps for the tree-walker's built-ins. It lives on the
/// VM's collected heap, reached from `VM.bridge`.
pub const State = struct {
    vm: *VM,
    env: *env_mod.Environment,
    /// An error from the VM that is passing through the tree-walker.
    pending: ?Error = null,
};

/// The state, made on first use.
pub fn state(vm: *VM) Error!*State {
    if (vm.bridge) |existing| return existing;
    const env = env_mod.Environment.create(vm.allocator, null) catch return error.OutOfMemory;
    env.io = vm.io orelse env.io;
    env.home_dir = vm.home_dir;
    env.tmp_dir = vm.tmp_dir;
    env.time_zone = vm.time_zone;
    env.environ = vm.environ;
    env.argv = vm.argv;
    env.lib_paths = vm.lib_paths;
    // Built-ins that parse source (`Fola::Web::Template`, `require` of a
    // template, `eval`) use the VM's parser.
    env.source_parser = vm.parser;
    env.script_path = vm.program_name;
    env.active_path = vm.program_name;
    env.data_offset = vm.data_offset;
    env.data_text = vm.data_text;
    const st = vm.allocator.create(State) catch return error.OutOfMemory;
    st.* = .{ .vm = vm, .env = env };
    vm.bridge = st;
    // One class per built-in name, for the VM and the tree-walker both.
    try vm.registerBuiltinClasses(&env.builtin_classes);
    // The classes the program has defined so far, which the tree-walker
    // finds by name.
    var defined = vm.named_constants.iterator();
    while (defined.next()) |entry| {
        if (entry.value_ptr.* == .class and !entry.value_ptr.class.is_builtin) {
            env.constants.put(vm.allocator, entry.key_ptr.*, entry.value_ptr.*) catch return error.OutOfMemory;
        }
    }
    return st;
}

fn hooks(st: *State) env_mod.VmBridge {
    return .{ .context = st, .call_closure = callClosure, .call_function = callFunction };
}

fn callClosure(context: *anyopaque, closure: *value.Closure, args: []const Value, self_value: ?Value) anyerror!Value {
    const st: *State = @ptrCast(@alignCast(context));
    const vm = st.vm;
    // A block the tree-walker runs with another `self` (`Router.new { get "/" ... }`,
    // `Builder.new { use ... }`) runs on the VM with that `self`.
    if (self_value) |v| vm.eval_self = v;
    const block_env = vm.blockEnvOf(closure) orelse vm.frames.items.len -| 1;
    return vm.callBlock(closure, block_env, args) catch |err| return keep(st, err);
}

fn callFunction(context: *anyopaque, func: *value.UserFunction, args: []const Value, block: ?*value.Closure, self_value: ?Value) anyerror!Value {
    const st: *State = @ptrCast(@alignCast(context));
    return st.vm.callFunction(func, self_value orelse .{ .nil = {} }, args, block) catch |err| return keep(st, err);
}

/// Pass the VM error `err` through the tree-walker.
fn keep(st: *State, err: Error) error{RaisedException} {
    st.pending = err;
    return error.RaisedException;
}

/// Run `receiver.method_name` (`receiver` null for a `Kernel` function) with
/// the `argc` arguments on the stack after `receiver_idx`. On `true`, they
/// and the receiver have been replaced by the result; `false` if the
/// tree-walker has no such method.
pub fn call(vm: *VM, receiver: ?Value, method_name: []const u8, receiver_idx: usize, argc: usize, block: ?*value.Closure) Error!bool {
    // The built-in may run blocks that move the stack: it gets a copy.
    const args = vm.allocator.alloc(Value, argc) catch return error.OutOfMemory;
    defer vm.allocator.free(args);
    @memcpy(args, vm.stack.items.items[receiver_idx + 1 ..][0..argc]);
    const found = try invoke(vm, receiver, method_name, args, block) orelse return false;
    vm.stack.items.shrinkRetainingCapacity(receiver_idx);
    try vm.stack.push(vm.allocator, found);
    return true;
}

/// `call` for arguments not on the stack: the result, or `null` if the
/// tree-walker has no such method.
pub fn invoke(vm: *VM, receiver: ?Value, method_name: []const u8, args: []const Value, block: ?*value.Closure) Error!?Value {
    const st = try state(vm);
    const saved = eval.vm_bridge;
    eval.vm_bridge = hooks(st);
    defer eval.vm_bridge = saved;
    const result = eval.bridgeCall(receiver, method_name, args, block, st.env, vm.allocator, vm.writer) catch |err| return convert(st, err);
    try runPendingTraps(vm);
    return result;
}

/// Run the handlers of the signals trapped with `trap` that have arrived,
/// as the tree-walker does between statements. The VM calls this before
/// each method call, once it has a bridge (which `trap` creates).
pub fn runPendingTraps(vm: *VM) Error!void {
    const st = vm.bridge orelse return;
    if (!processes.anyPending()) return;
    const saved = eval.vm_bridge;
    eval.vm_bridge = hooks(st);
    defer eval.vm_bridge = saved;
    eval.bridgeRunPendingTraps(st.env, vm.allocator, vm.writer) catch |err| return convert(st, err);
}

/// The constant `name` (`ENV`, `ARGV`, `DATA`, a core class the VM
/// doesn't define itself), or `null`.
pub fn constant(vm: *VM, name: []const u8) Error!?Value {
    const st = try state(vm);
    return eval.bridgeConstant(st.env, vm.allocator, name) catch |err| return convert(st, err);
}

/// Run the script's `EXIT` trap, if it set one (`trap("EXIT") { ... }`).
pub fn runExitTrap(vm: *VM) Error!void {
    const st = vm.bridge orelse return;
    const saved = eval.vm_bridge;
    eval.vm_bridge = hooks(st);
    defer eval.vm_bridge = saved;
    eval.runExitTrap(st.env, vm.allocator, vm.writer) catch |err| return convert(st, err);
}

/// The VM's error for the tree-walker's `err`.
fn convert(st: *State, err: eval.EvalError) Error {
    if (st.pending) |pending| {
        st.pending = null;
        return pending;
    }
    switch (err) {
        error.RaisedException => {
            st.vm.unwinding = st.env.pending_exception;
            st.env.pending_exception = .{ .nil = {} };
            return error.Unwind;
        },
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => return error.WriteFailed,
        error.NoBlockGiven => return error.NoBlockGiven,
        error.ThreadKilled => return error.ThreadKilled,
        error.UnknownMethod => return error.UnknownMethod,
        error.DivisionByZero => return error.DivisionByZero,
        error.ArgumentError => return error.ArgumentError,
        error.IndexError, error.KeyError => return error.IndexError,
        else => return error.TypeMismatch,
    }
}

/// `parent::name` for a class the tree-walker defines constants of
/// (`Process::CLOCK_MONOTONIC`, `File::SEPARATOR`, ...), or `null`.
pub fn scopedConstant(vm: *VM, parent: *value.Class, name: []const u8) Error!?Value {
    const st = try state(vm);
    if (eval.bridgeScopedConstant(st.env, vm.allocator, parent, name) catch |err| return convert(st, err)) |v| return v;
    // `Process::CLOCK_MONOTONIC` and the like are what the tree-walker
    // answers a call of that name with.
    return invoke(vm, .{ .class = parent }, name, &.{}, null);
}

/// `left op right` for an object with operators of the tree-walker's
/// (`Time + 5`, `Date - Date`, `Pathname / "x"`, ...), or `null` if `left`
/// has none.
pub fn binary(vm: *VM, op: @import("ast").BinOp, left: Value, right: Value) Error!?Value {
    if (left != .object and left != .array) return null;
    const st = try state(vm);
    return eval.bridgeBinary(op, left, right, st.env, vm.allocator) catch |err| return convert(st, err);
}
