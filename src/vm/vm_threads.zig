//! Concurrency on the bytecode VM: `Thread`, `Mutex`, `Queue`, `SizedQueue`,
//! `ConditionVariable`, `Fiber` and `Ractor`, and `Kernel#sleep`.
//!
//! The scheduling is the tree-walker's (`thread.zig`): every Ruby thread
//! runs on its own OS thread, and the threads take turns holding a global
//! interpreter lock, so the one `VM` (and its heap) is only ever touched by
//! one of them. What the VM adds is the state that is each thread's own:
//! its position in the code, operand stack, call frames and exception
//! handlers are a `vm.ThreadState`, which the running thread keeps in the
//! `VM`'s own fields and which is saved and restored whenever the lock
//! changes hands (`Hooks` below). Each thread also runs its blocks in its
//! own native stack, so a built-in such as `Integer#times` that is in the
//! middle of running a block can be switched away from, which is what lets
//! a `Fiber` yield from inside one.
//!
//! The collector sees every thread: the states of the threads that are
//! waiting hang off their `thread.Thread`s, which the scheduler (a field of
//! the `VM`, so a root) keeps, and the native stacks of waiting threads are
//! scanned too (`gc_heap.ForeignStack`).
//!
//! A block given to `Thread.new`, `Fiber.new` or `Ractor.new` reaches the
//! local variables around it as any block does, through the frame it was
//! written in; for a thread that frame belongs to another thread's stack
//! (see `ThreadState.env_state`). Such a block can use those locals only
//! while the frame that wrote it is still running.
//!
//! A `Ractor` is a thread that is isolated from the rest of the program: it
//! has no global variables, can't define classes or change shared ones, can't
//! reach the locals around its block, and exchanges only copies of simple
//! values with the code that created it (`copyMessage`), as on the
//! tree-walker.

const std = @import("std");
const value = @import("value");
const vm_mod = @import("vm.zig");
const threads = @import("thread.zig");
const exceptions = @import("exceptions.zig");
const array_mod = @import("array.zig");
const hash_mod = @import("hash.zig");

const VM = vm_mod.VM;
const Error = vm_mod.Error;
const ThreadState = vm_mod.ThreadState;
const Value = value.Value;

//--------------------------------------------------------------------------
// The scheduler
//--------------------------------------------------------------------------

/// How the scheduler swaps the VM's per-thread state when the lock changes
/// hands.
const hooks_vtable = struct {
    fn save(context: *anyopaque, t: *threads.Thread) void {
        const vm: *VM = @ptrCast(@alignCast(context));
        vm.captureState(stateOf(t));
    }
    fn restore(context: *anyopaque, t: *threads.Thread) void {
        const vm: *VM = @ptrCast(@alignCast(context));
        vm.installState(stateOf(t));
    }
};

fn stateOf(t: *threads.Thread) *ThreadState {
    return @ptrCast(@alignCast(t.vm_state.?));
}

fn vmOf(t: *threads.Thread) *VM {
    return @ptrCast(@alignCast(t.scheduler.hooks.?.context));
}

/// The VM's scheduler, started on first use with the calling thread as the
/// main thread.
fn ensureScheduler(vm: *VM) Error!*threads.Scheduler {
    if (vm.scheduler) |s| return s;
    const main_object = try vm.allocateObject(try vm.builtinClass("Thread"));
    const scheduler = threads.Scheduler.create(vm.allocator, null, main_object) catch return error.OutOfMemory;
    errdefer scheduler.destroy();
    const state = vm.allocator.create(ThreadState) catch return error.OutOfMemory;
    state.* = .{};
    scheduler.main.vm_state = state;
    main_object.native_thread = scheduler.main;
    scheduler.attach(vm.heap, .{
        .context = vm,
        .save = hooks_vtable.save,
        .restore = hooks_vtable.restore,
    }) catch return error.OutOfMemory;
    vm.scheduler = scheduler;
    return scheduler;
}

/// The thread running this code.
fn currentThread(vm: *VM) Error!*threads.Thread {
    if (threads.current()) |t| if (vm.scheduler != null) return t;
    return (try ensureScheduler(vm)).main;
}

/// Stop every thread but the main one, and wait for them: the program is
/// over. A no-op if it never started a thread.
pub fn shutdown(vm: *VM) void {
    const scheduler = vm.scheduler orelse return;
    // The threads being stopped still run VM code (and reach checkpoints,
    // where they notice), so the scheduler stays until they are gone.
    scheduler.destroy();
    vm.scheduler = null;
}

/// Before each instruction of a program that has started threads: let the
/// others run once this one has had its turn, and stop it if it was killed.
pub fn checkpoint(_: *VM) Error!void {
    const t = threads.current() orelse return;
    t.scheduler.checkpoint(t) catch return error.ThreadKilled;
}

/// Whether the running code is a Ractor's.
pub fn isolated(_: *VM) bool {
    const t = threads.current() orelse return false;
    return t.actor != null;
}

/// Raise `Ractor::IsolationError`.
pub fn isolation(vm: *VM, message: []const u8) Error {
    return raise(vm, "Ractor::IsolationError", message);
}

/// Raise a `class_name` exception: it leaves the built-in as
/// `error.Unwind`, and `VM.execute` raises it.
fn raise(vm: *VM, class_name: []const u8, message: []const u8) Error {
    vm.unwinding = try vm.newException(try vm.builtinClass(class_name), .{ .string = message });
    return error.Unwind;
}

fn threadError(vm: *VM, message: []const u8) Error {
    return raise(vm, "ThreadError", message);
}

//--------------------------------------------------------------------------
// Dispatch
//--------------------------------------------------------------------------

const max_args = 16;

fn isBuiltin(class: *value.Class, name: []const u8) bool {
    return class.is_builtin and std.mem.eql(u8, class.name, name);
}

fn finish(vm: *VM, receiver_idx: usize, result: Value) Error!bool {
    vm.stack.items.shrinkRetainingCapacity(receiver_idx);
    try vm.stack.push(vm.allocator, result);
    return true;
}

/// A call of `name` on `receiver` (with its arguments above `receiver_idx`
/// on the stack, and `block`, if any, already popped), when it's one of the
/// threading built-ins; replaces them with the result and answers `true`.
/// `false`, leaving the stack alone, if it isn't.
pub fn call(vm: *VM, receiver: Value, name: []const u8, receiver_idx: usize, block: ?*value.Closure, implicit: bool) Error!bool {
    if (implicit and std.mem.eql(u8, name, "sleep") and vm.objectMethod("sleep") == null) {
        var buffer: [max_args]Value = undefined;
        const raw = vm.stack.items.items[receiver_idx + 1 ..];
        if (raw.len > 1) return error.ArityMismatch;
        const args = buffer[0..raw.len];
        @memcpy(args, raw);
        return finish(vm, receiver_idx, try sleep(vm, args));
    }
    switch (receiver) {
        .class => |class| {
            if (!class.is_builtin) return false;
            return classCall(vm, class, name, receiver_idx, block);
        },
        .object => |o| {
            if (o.native_thread != null or o.native_mutex != null or o.native_sync != null or o.native_fiber != null or o.native_actor != null) {
                var buffer: [max_args]Value = undefined;
                const raw = vm.stack.items.items[receiver_idx + 1 ..];
                if (raw.len > max_args) return false;
                const args = buffer[0..raw.len];
                @memcpy(args, raw);
                return objectCall(vm, o, name, args, receiver_idx, block);
            }
        },
        else => {},
    }
    return false;
}

fn classCall(vm: *VM, class: *value.Class, name: []const u8, receiver_idx: usize, block: ?*value.Closure) Error!bool {
    const is_thread = isBuiltin(class, "Thread");
    const is_fiber = !is_thread and isBuiltin(class, "Fiber");
    const is_ractor = !is_thread and !is_fiber and isBuiltin(class, "Ractor");
    const is_mutex = !is_thread and !is_fiber and !is_ractor and isBuiltin(class, "Mutex");
    const is_queue = !is_thread and !is_fiber and !is_ractor and !is_mutex and (isBuiltin(class, "Queue") or isBuiltin(class, "SizedQueue"));
    const is_condition = !is_thread and !is_fiber and !is_ractor and !is_mutex and !is_queue and isBuiltin(class, "ConditionVariable");
    if (!is_thread and !is_fiber and !is_ractor and !is_mutex and !is_queue and !is_condition) return false;

    var buffer: [max_args]Value = undefined;
    const raw = vm.stack.items.items[receiver_idx + 1 ..];
    if (raw.len > max_args) return error.ArityMismatch;
    const args = buffer[0..raw.len];
    @memcpy(args, raw);

    if (is_thread) return threadClassCall(vm, name, args, receiver_idx, block);
    if (is_fiber) return fiberClassCall(vm, name, args, receiver_idx, block);
    if (is_ractor) return ractorClassCall(vm, name, args, receiver_idx, block);
    if (!std.mem.eql(u8, name, "new")) return false;
    if (is_mutex) {
        if (args.len != 0) return error.ArityMismatch;
        const scheduler = try ensureScheduler(vm);
        const object = try vm.allocateObject(class);
        object.native_mutex = scheduler.newMutex() catch return error.OutOfMemory;
        return finish(vm, receiver_idx, .{ .object = object });
    }
    if (is_condition) {
        if (args.len != 0) return error.ArityMismatch;
        _ = try ensureScheduler(vm);
        const object = try vm.allocateObject(class);
        const condition = vm.allocator.create(SyncCondition) catch return error.OutOfMemory;
        condition.* = .{};
        object.native_sync = condition;
        object.native_sync_deinit = SyncCondition.deinit;
        return finish(vm, receiver_idx, .{ .object = object });
    }
    const sized = isBuiltin(class, "SizedQueue");
    if (args.len != (if (sized) @as(usize, 1) else 0)) return error.ArityMismatch;
    var capacity: ?usize = null;
    if (sized) {
        if (args[0] != .integer) return error.TypeMismatch;
        if (args[0].integer <= 0) return raise(vm, "ArgumentError", "queue size must be positive");
        capacity = @intCast(args[0].integer);
    }
    _ = try ensureScheduler(vm);
    const object = try vm.allocateObject(class);
    const queue = vm.allocator.create(SyncQueue) catch return error.OutOfMemory;
    queue.* = .{ .capacity = capacity };
    object.native_sync = queue;
    object.native_sync_deinit = noDeinit;
    return finish(vm, receiver_idx, .{ .object = object });
}

/// Objects are freed by the collector; nothing here needs closing.
fn noDeinit(_: *anyopaque, _: std.mem.Allocator) void {}

fn objectCall(vm: *VM, object: *value.Object, name: []const u8, args: []const Value, receiver_idx: usize, block: ?*value.Closure) Error!bool {
    if (object.native_mutex) |ptr| {
        const mutex: *threads.Mutex = @ptrCast(@alignCast(ptr));
        return mutexCall(vm, object, mutex, name, args, receiver_idx, block);
    }
    if (object.native_actor) |ptr| return actorCall(vm, object, @ptrCast(@alignCast(ptr)), name, args, receiver_idx);
    if (object.native_fiber) |ptr| return fiberCall(vm, object, @ptrCast(@alignCast(ptr)), name, args, receiver_idx);
    if (object.native_sync) |ptr| return syncCall(vm, object, ptr, name, args, receiver_idx);
    const target: *threads.Thread = @ptrCast(@alignCast(object.native_thread orelse return false));
    return threadCall(vm, object, target, name, args, receiver_idx);
}

/// Route the `<<` binary operator through the same queue implementation as
/// `Queue#push`. The compiler emits `<<` as an arithmetic opcode, so without
/// this bridge `SizedQueue << item` falls through to integer shift handling.
pub fn lshift(vm: *VM, receiver: Value, item: Value) Error!?Value {
    if (receiver != .object) return null;
    const object = receiver.object;
    const ptr = object.native_sync orelse return null;
    if (!isBuiltin(object.class, "Queue") and !isBuiltin(object.class, "SizedQueue")) return null;

    const receiver_idx = vm.stack.items.items.len;
    try vm.stack.push(vm.allocator, receiver);
    errdefer vm.stack.items.shrinkRetainingCapacity(receiver_idx);
    try vm.stack.push(vm.allocator, item);
    const args = [_]Value{item};
    if (!try syncCall(vm, object, ptr, "<<", &args, receiver_idx)) unreachable;
    return try vm.stack.pop();
}

//--------------------------------------------------------------------------
// Arguments and results
//--------------------------------------------------------------------------

/// A timeout in seconds (`join(limit)`, `sleep(duration)`); `nil` means
/// none.
fn secondsArg(vm: *VM, val: Value) Error!?f64 {
    const seconds: f64 = switch (val) {
        .nil => return null,
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.TypeMismatch,
    };
    if (seconds < 0 or std.math.isNan(seconds)) return raise(vm, "ArgumentError", "time interval must not be negative");
    return seconds;
}

fn expectArity(args: []const Value, min: usize, max: usize) Error!void {
    if (args.len < min or args.len > max) return error.ArityMismatch;
}

/// A `Thread#[]` key: a Symbol or String, by name.
fn keyArg(val: Value) Error![]const u8 {
    return switch (val) {
        .symbol, .string => |s| s,
        else => error.TypeMismatch,
    };
}

fn keysOf(vm: *VM, map: *std.StringArrayHashMapUnmanaged(Value)) Error!Value {
    const list = array_mod.create(vm.allocator) catch return error.OutOfMemory;
    for (map.keys()) |key| list.append(vm.allocator, .{ .symbol = key }) catch return error.OutOfMemory;
    return .{ .array = list };
}

fn putKey(vm: *VM, map: *std.StringArrayHashMapUnmanaged(Value), key: []const u8, val: Value) Error!void {
    // `nil` deletes, as in Ruby (`keys` leaves it out).
    if (val == .nil) {
        if (map.getIndex(key)) |index| {
            const owned_key = map.keys()[index];
            _ = map.orderedRemoveAt(index);
            vm.allocator.free(owned_key);
        }
        return;
    }
    const gop = map.getOrPut(vm.allocator, key) catch return error.OutOfMemory;
    if (!gop.found_existing) gop.key_ptr.* = vm.allocator.dupe(u8, key) catch return error.OutOfMemory;
    gop.value_ptr.* = val;
}

/// The arguments of a `yield`/`resume`/`push`, as one value.
fn packed_(vm: *VM, args: []const Value) Error!Value {
    if (args.len == 0) return .{ .nil = {} };
    if (args.len == 1) return args[0];
    const list = array_mod.copy(vm.allocator, args) catch return error.OutOfMemory;
    return .{ .array = list };
}

/// `Kernel#sleep(duration = nil)`: block the running thread (letting the
/// others run) for `duration` seconds, or until `Thread#wakeup`/`run` when
/// none is given; answers the whole seconds slept.
fn sleep(vm: *VM, args: []const Value) Error!Value {
    const seconds = if (args.len == 1) try secondsArg(vm, args[0]) else null;
    const scheduler = try ensureScheduler(vm);
    const t = try currentThread(vm);
    const start = threads.monotonicNow();
    if (scheduler.sleep(t, if (seconds) |s| threads.deadlineAfter(s) else null) == .killed) return error.ThreadKilled;
    return .{ .integer = @intFromFloat(@round(threads.secondsSince(start))) };
}

//--------------------------------------------------------------------------
// Thread
//--------------------------------------------------------------------------

/// The body of a spawned thread (or fiber, or Ractor): its block, run in a
/// stack of its own. The scheduler has installed the thread's own (empty)
/// state in the VM by the time this runs.
fn runThread(t: *threads.Thread) void {
    const vm = vmOf(t);
    exceptions.setThreadStackSize(threads.stack_size);
    const state = stateOf(t);
    // The base frame's `self` only matters to a block with no frame of its
    // own to take it from.
    const self_value: Value = if (state.env) |env| env.frame.self else vm.main_object;
    vm.pushFrame(vm.allocator, null, null, self_value) catch |err| {
        t.failure = err;
        return;
    };
    if (vm.callBlockIn(&t.block, null, state.env, t.args)) |result| {
        t.result = result;
    } else |err| switch (err) {
        error.ThreadKilled => t.killed = true,
        error.UncaughtException => {
            t.failure = err;
            t.exception = vm.uncaught_exception;
        },
        error.Unwind => {
            // An exception that no handler on this thread took.
            t.failure = error.UncaughtException;
            t.exception = vm.unwinding;
        },
        else => t.failure = err,
    }
}

/// After `target` finished: its value, or what it raised, re-raised.
fn threadOutcome(vm: *VM, target: *threads.Thread) Error!Value {
    if (target.failure) |err| {
        if (err == error.UncaughtException) {
            vm.unwinding = target.exception;
            return error.Unwind;
        }
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return raise(vm, "RuntimeError", @errorName(err));
    }
    return target.result;
}

/// `Thread#status`: `"run"`, `"sleep"`, `"aborting"`, `false` (finished
/// normally or killed), or `nil` (ended by an exception).
fn threadStatus(t: *threads.Thread) Value {
    if (t.finished) return if (t.failure != null) .{ .nil = {} } else .{ .boolean = false };
    if (t.kill_requested) return .{ .string = "aborting" };
    return .{ .string = if (t.blocked) "sleep" else "run" };
}

/// A new thread, fiber or Ractor running `block`, with the Ruby object `object` for it.
fn spawn(vm: *VM, scheduler: *threads.Scheduler, t: *threads.Thread, comptime run: fn (*threads.Thread) void, what: []const u8) Error!void {
    scheduler.spawn(t, run) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => {
            const message = if (threads.supported)
                try std.fmt.allocPrint(vm.allocator, "can't create {s}: Resource temporarily unavailable", .{what})
            else
                try std.fmt.allocPrint(vm.allocator, "can't create {s}: threads are not supported on this platform", .{what});
            return threadError(vm, try vm.internString(message));
        },
    };
}

/// The state for a thread that will run `block`, written in the running
/// frame of the running thread (or the frame `blockEnvOf` finds for it).
fn newState(vm: *VM, block: *value.Closure) Error!*ThreadState {
    const state = vm.allocator.create(ThreadState) catch return error.OutOfMemory;
    state.* = .{};
    state.env = try captureFrame(vm, vm.blockEnvOf(block) orelse vm.frames.items.len - 1);
    return state;
}

/// The `Env` standing for frame `index` of the running thread and for the
/// frames it was written in, made once however many threads ask. They keep
/// their locals alive after the frames return (see `VM.detachFrames`).
fn captureFrame(vm: *VM, index: usize) Error!*vm_mod.Env {
    for (vm.captures.items) |env| if (env.index == index) return env;
    const frame = vm.frames.items[index];
    const env = vm.allocator.create(vm_mod.Env) catch return error.OutOfMemory;
    env.* = .{ .frame = frame, .index = index, .state = stateOf(try currentThread(vm)) };
    vm.captures.append(vm.allocator, env) catch return error.OutOfMemory;
    env.parent = if (frame.captured_env) |outer| outer else if (frame.env_frame) |outer| try captureFrame(vm, outer) else null;
    return env;
}

fn threadClassCall(vm: *VM, name: []const u8, args: []const Value, receiver_idx: usize, block: ?*value.Closure) Error!bool {
    if (std.mem.eql(u8, name, "new") or std.mem.eql(u8, name, "start") or std.mem.eql(u8, name, "fork")) {
        // `Thread.new(*args) { |*args| ... }`.
        const b = block orelse return threadError(vm, "must be called with a block");
        const scheduler = try ensureScheduler(vm);
        const object = try vm.allocateObject(try vm.builtinClass("Thread"));
        const t = vm.allocator.create(threads.Thread) catch return error.OutOfMemory;
        t.* = .{
            .scheduler = scheduler,
            .object = object,
            .block = b.*,
            .args = vm.allocator.dupe(Value, args) catch return error.OutOfMemory,
            .writer = vm.writer,
        };
        t.vm_state = try newState(vm, b);
        object.native_thread = t;
        try spawn(vm, scheduler, t, runThread, "Thread");
        return finish(vm, receiver_idx, .{ .object = object });
    }
    if (args.len != 0) return false;
    if (std.mem.eql(u8, name, "current")) return finish(vm, receiver_idx, .{ .object = (try currentThread(vm)).object });
    if (std.mem.eql(u8, name, "main")) return finish(vm, receiver_idx, .{ .object = (try ensureScheduler(vm)).main.object });
    if (std.mem.eql(u8, name, "list")) {
        const scheduler = try ensureScheduler(vm);
        const list = array_mod.create(vm.allocator) catch return error.OutOfMemory;
        for (scheduler.threads.items) |t| {
            if (t.alive() and t.fiber == null and t.actor == null) list.append(vm.allocator, .{ .object = t.object }) catch return error.OutOfMemory;
        }
        return finish(vm, receiver_idx, .{ .array = list });
    }
    if (std.mem.eql(u8, name, "pass")) {
        const scheduler = try ensureScheduler(vm);
        scheduler.pass(try currentThread(vm));
        return finish(vm, receiver_idx, .{ .nil = {} });
    }
    if (std.mem.eql(u8, name, "exit")) {
        // `Thread.exit` kills the running thread.
        const t = try currentThread(vm);
        t.kill_requested = true;
        t.dying = true;
        return error.ThreadKilled;
    }
    return false;
}

fn threadCall(vm: *VM, object: *value.Object, target: *threads.Thread, name: []const u8, args: []const Value, receiver_idx: usize) Error!bool {
    const scheduler = target.scheduler;
    const self = try currentThread(vm);
    const is = struct {
        fn m(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.m;
    if (is(name, "join") or is(name, "value")) {
        const joining = is(name, "join");
        try expectArity(args, 0, if (joining) 1 else 0);
        if (target == self) return threadError(vm, "Target thread must not be current thread");
        if (target == scheduler.main) return threadError(vm, "Target thread must not be main thread");
        const limit = if (args.len == 1) try secondsArg(vm, args[0]) else null;
        switch (scheduler.join(self, target, if (limit) |s| threads.deadlineAfter(s) else null)) {
            .ready => {},
            .timed_out => return finish(vm, receiver_idx, .{ .nil = {} }),
            .killed => return error.ThreadKilled,
        }
        const result = try threadOutcome(vm, target);
        return finish(vm, receiver_idx, if (joining) .{ .object = object } else result);
    }
    if (is(name, "kill") or is(name, "terminate") or is(name, "exit")) {
        try expectArity(args, 0, 0);
        if (target == self) {
            target.kill_requested = true;
            target.dying = true;
            return error.ThreadKilled;
        }
        scheduler.kill(target);
        return finish(vm, receiver_idx, .{ .object = object });
    }
    if (is(name, "alive?")) return finish(vm, receiver_idx, .{ .boolean = target.alive() });
    if (is(name, "status")) return finish(vm, receiver_idx, threadStatus(target));
    if (is(name, "stop?")) return finish(vm, receiver_idx, .{ .boolean = target.finished or target.blocked });
    if (is(name, "name")) return finish(vm, receiver_idx, target.name);
    if (is(name, "name=")) {
        try expectArity(args, 1, 1);
        if (args[0] != .nil and args[0] != .string) return error.TypeMismatch;
        target.name = args[0];
        return finish(vm, receiver_idx, args[0]);
    }
    const local = is(name, "[]") or is(name, "[]=") or is(name, "key?") or is(name, "keys");
    const variable = is(name, "thread_variable_get") or is(name, "thread_variable_set") or is(name, "thread_variable?") or is(name, "thread_variables");
    if (local or variable) {
        const map = if (local) &target.locals else &target.variables;
        if (is(name, "[]") or is(name, "thread_variable_get")) {
            try expectArity(args, 1, 1);
            return finish(vm, receiver_idx, map.get(try keyArg(args[0])) orelse .{ .nil = {} });
        }
        if (is(name, "[]=") or is(name, "thread_variable_set")) {
            try expectArity(args, 2, 2);
            try putKey(vm, map, try keyArg(args[0]), args[1]);
            return finish(vm, receiver_idx, args[1]);
        }
        if (is(name, "key?") or is(name, "thread_variable?")) {
            try expectArity(args, 1, 1);
            return finish(vm, receiver_idx, .{ .boolean = map.contains(try keyArg(args[0])) });
        }
        try expectArity(args, 0, 0);
        return finish(vm, receiver_idx, try keysOf(vm, map));
    }
    if (is(name, "wakeup") or is(name, "run")) {
        if (target.finished) return threadError(vm, "killed thread");
        scheduler.wakeup(target);
        if (is(name, "run")) scheduler.pass(self);
        return finish(vm, receiver_idx, .{ .object = object });
    }
    if (is(name, "inspect") or is(name, "to_s")) {
        const label = switch (threadStatus(target)) {
            .string => |s| s,
            else => "dead",
        };
        const text = if (target.name == .string)
            try std.fmt.allocPrint(vm.allocator, "#<Thread:0x{x}@{s} {s}>", .{ @intFromPtr(target), target.name.string, label })
        else
            try std.fmt.allocPrint(vm.allocator, "#<Thread:0x{x} {s}>", .{ @intFromPtr(target), label });
        return finish(vm, receiver_idx, .{ .string = try vm.internString(text) });
    }
    return false;
}

//--------------------------------------------------------------------------
// Mutex
//--------------------------------------------------------------------------

fn mutexCall(vm: *VM, object: *value.Object, mutex: *threads.Mutex, name: []const u8, args: []const Value, receiver_idx: usize, block: ?*value.Closure) Error!bool {
    const is = struct {
        fn m(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.m;
    const known = is(name, "lock") or is(name, "unlock") or is(name, "try_lock") or is(name, "locked?") or is(name, "owned?") or is(name, "synchronize");
    if (!known) return false;
    if (args.len != 0) return error.ArityMismatch;
    const scheduler = try ensureScheduler(vm);
    const self = try currentThread(vm);
    if (is(name, "lock")) {
        try mutexLock(vm, scheduler, self, mutex);
        return finish(vm, receiver_idx, .{ .object = object });
    }
    if (is(name, "unlock")) {
        try mutexUnlock(vm, scheduler, self, mutex);
        return finish(vm, receiver_idx, .{ .object = object });
    }
    if (is(name, "try_lock")) return finish(vm, receiver_idx, .{ .boolean = scheduler.ownerOf(mutex) != self and scheduler.tryLockMutex(self, mutex) });
    if (is(name, "locked?")) return finish(vm, receiver_idx, .{ .boolean = scheduler.ownerOf(mutex) != null });
    if (is(name, "owned?")) return finish(vm, receiver_idx, .{ .boolean = scheduler.ownerOf(mutex) == self });
    // `mutex.synchronize { ... }`: the block's value, with the lock released
    // however the block ends.
    const b = block orelse return threadError(vm, "must be called with a block");
    try mutexLock(vm, scheduler, self, mutex);
    const result = vm.callBlock(b, vm.blockEnvOf(b) orelse vm.frames.items.len - 1, &.{}) catch |err| {
        if (scheduler.ownerOf(mutex) == self) scheduler.unlockMutex(self, mutex);
        return err;
    };
    if (scheduler.ownerOf(mutex) == self) scheduler.unlockMutex(self, mutex);
    return finish(vm, receiver_idx, result);
}

fn mutexLock(vm: *VM, scheduler: *threads.Scheduler, self: *threads.Thread, mutex: *threads.Mutex) Error!void {
    if (scheduler.ownerOf(mutex) == self) return threadError(vm, "deadlock; recursive locking");
    scheduler.lockMutex(self, mutex) catch |err| return err;
}

fn mutexUnlock(vm: *VM, scheduler: *threads.Scheduler, self: *threads.Thread, mutex: *threads.Mutex) Error!void {
    const owner = scheduler.ownerOf(mutex) orelse return threadError(vm, "Attempt to unlock a mutex which is not locked");
    if (owner != self) return threadError(vm, "Attempt to unlock a mutex which is locked by another thread/fiber");
    scheduler.unlockMutex(self, mutex);
}

//--------------------------------------------------------------------------
// Queue, SizedQueue and ConditionVariable
//--------------------------------------------------------------------------

// They wait on the scheduler's wakeup condition. Blocked predicates are read
// under its lock; callers change state while holding the interpreter lock.

const SyncQueue = struct {
    items: std.ArrayList(Value) = .empty,
    capacity: ?usize = null,
};

/// The threads waiting on a `ConditionVariable`, in the order they began to
/// wait: each takes a ticket and `signal` releases the oldest ticket still
/// waiting, so the waiters wake first-in first-out and a thread can't take a
/// signal meant for another.
const SyncCondition = struct {
    next_ticket: u64 = 0,
    waiting: std.ArrayList(u64) = .empty,
    fn deinit(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *SyncCondition = @ptrCast(@alignCast(ptr));
        self.waiting.deinit(allocator);
        allocator.destroy(self);
    }
    /// Take the next ticket. Called under the scheduler's lock.
    fn enter(self: *SyncCondition, allocator: std.mem.Allocator) error{OutOfMemory}!u64 {
        const ticket = self.next_ticket;
        try self.waiting.append(allocator, ticket);
        self.next_ticket += 1;
        return ticket;
    }
    /// Stop waiting with `ticket`, signaled or not. Called under the lock.
    fn leave(self: *SyncCondition, ticket: u64) void {
        if (std.mem.indexOfScalar(u64, self.waiting.items, ticket)) |i| _ = self.waiting.orderedRemove(i);
    }
    /// Release the oldest waiter (`signal`) or all of them (`broadcast`).
    fn release(self: *SyncCondition, all: bool) void {
        if (all) self.waiting.clearRetainingCapacity() else if (self.waiting.items.len > 0) _ = self.waiting.orderedRemove(0);
    }
};

const QueueReady = struct {
    queue: *SyncQueue,
    space: bool,
    pub fn ready(self: QueueReady) bool {
        return if (self.space) self.queue.items.items.len < self.queue.capacity.? else self.queue.items.items.len > 0;
    }
};

const ConditionReady = struct {
    condition: *SyncCondition,
    ticket: u64,
    thread: *threads.Thread,
    pub fn ready(self: ConditionReady) bool {
        if (std.mem.indexOfScalar(u64, self.condition.waiting.items, self.ticket) == null) return true;
        // `Thread#run` and `Thread#wakeup` end the wait early.
        if (!self.thread.wakeup_pending) return false;
        self.thread.wakeup_pending = false;
        return true;
    }
};

fn syncCall(vm: *VM, object: *value.Object, ptr: *anyopaque, name: []const u8, args: []const Value, receiver_idx: usize) Error!bool {
    const scheduler = try ensureScheduler(vm);
    const self = try currentThread(vm);
    const is = struct {
        fn m(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.m;
    if (isBuiltin(object.class, "ConditionVariable")) {
        const condition: *SyncCondition = @ptrCast(@alignCast(ptr));
        if (is(name, "signal") or is(name, "broadcast")) {
            try expectArity(args, 0, 0);
            _ = scheduler.lockState();
            condition.release(is(name, "broadcast"));
            scheduler.unlockState();
            scheduler.notify();
            return finish(vm, receiver_idx, .{ .object = object });
        }
        if (!is(name, "wait")) return false;
        try expectArity(args, 1, 2);
        if (args[0] != .object) return error.TypeMismatch;
        const mutex: *threads.Mutex = @ptrCast(@alignCast(args[0].object.native_mutex orelse return error.TypeMismatch));
        if (scheduler.ownerOf(mutex) != self) return threadError(vm, "mutex not owned");
        const seconds = if (args.len == 2) try secondsArg(vm, args[1]) else null;
        _ = scheduler.lockState();
        const ticket = condition.enter(vm.allocator) catch {
            scheduler.unlockState();
            return error.OutOfMemory;
        };
        scheduler.unlockState();
        scheduler.unlockMutex(self, mutex);
        const wake = scheduler.block(self, ConditionReady{ .condition = condition, .ticket = ticket, .thread = self }, if (seconds) |s| threads.deadlineAfter(s) else null, .interruptible);
        _ = scheduler.lockState();
        condition.leave(ticket);
        scheduler.unlockState();
        try mutexLock(vm, scheduler, self, mutex);
        if (wake == .killed) return error.ThreadKilled;
        return finish(vm, receiver_idx, .{ .object = object });
    }
    const queue: *SyncQueue = @ptrCast(@alignCast(ptr));
    if (is(name, "push") or is(name, "enq") or is(name, "<<")) {
        try expectArity(args, 1, 2);
        const nonblock = args.len == 2 and args[1] != .nil and !(args[1] == .boolean and !args[1].boolean);
        if (queue.capacity != null) while (queue.items.items.len >= queue.capacity.?) {
            if (nonblock) return threadError(vm, "queue full");
            if (scheduler.block(self, QueueReady{ .queue = queue, .space = true }, null, .interruptible) == .killed) return error.ThreadKilled;
        };
        _ = scheduler.lockState();
        const appended = queue.items.append(vm.allocator, args[0]);
        scheduler.unlockState();
        appended catch return error.OutOfMemory;
        scheduler.notify();
        return finish(vm, receiver_idx, .{ .object = object });
    }
    if (is(name, "pop") or is(name, "deq") or is(name, "shift")) {
        try expectArity(args, 0, 1);
        const nonblock = args.len == 1 and args[0] != .nil and !(args[0] == .boolean and !args[0].boolean);
        while (queue.items.items.len == 0) {
            if (nonblock) return threadError(vm, "queue empty");
            if (scheduler.block(self, QueueReady{ .queue = queue, .space = false }, null, .interruptible) == .killed) return error.ThreadKilled;
        }
        _ = scheduler.lockState();
        const item = queue.items.orderedRemove(0);
        scheduler.unlockState();
        scheduler.notify();
        return finish(vm, receiver_idx, item);
    }
    if (is(name, "size") or is(name, "length")) {
        try expectArity(args, 0, 0);
        return finish(vm, receiver_idx, .{ .integer = @intCast(queue.items.items.len) });
    }
    if (is(name, "empty?")) {
        try expectArity(args, 0, 0);
        return finish(vm, receiver_idx, .{ .boolean = queue.items.items.len == 0 });
    }
    if (is(name, "max") and queue.capacity != null) {
        try expectArity(args, 0, 0);
        return finish(vm, receiver_idx, .{ .integer = @intCast(queue.capacity.?) });
    }
    return false;
}

//--------------------------------------------------------------------------
// Fiber
//--------------------------------------------------------------------------

fn runFiber(t: *threads.Thread) void {
    const fiber = t.fiber.?;
    const scheduler = t.scheduler;
    if (scheduler.fiberWait(t, fiber, .running) == .killed) return;
    runThread(t);
    scheduler.fiberHandoff(fiber, .dead, t.result);
}

fn fiberClassCall(vm: *VM, name: []const u8, args: []const Value, receiver_idx: usize, block: ?*value.Closure) Error!bool {
    if (std.mem.eql(u8, name, "yield")) {
        const t = try currentThread(vm);
        const fiber = t.fiber orelse return raise(vm, "FiberError", "attempt to yield on a root fiber");
        const yielded = try packed_(vm, args);
        t.scheduler.fiberHandoff(fiber, .suspended, yielded);
        if (t.scheduler.fiberWait(t, fiber, .running) == .killed) return error.ThreadKilled;
        return finish(vm, receiver_idx, fiber.value);
    }
    if (!std.mem.eql(u8, name, "new")) return false;
    if (args.len != 0) return error.ArityMismatch;
    const b = block orelse return raise(vm, "ArgumentError", "tried to create Fiber object without a block");
    const scheduler = try ensureScheduler(vm);
    const object = try vm.allocateObject(try vm.builtinClass("Fiber"));
    const owner = try currentThread(vm);
    const t = vm.allocator.create(threads.Thread) catch return error.OutOfMemory;
    const fiber = vm.allocator.create(threads.Fiber) catch return error.OutOfMemory;
    t.* = .{ .scheduler = scheduler, .object = owner.object, .block = b.*, .writer = vm.writer, .fiber = fiber };
    t.vm_state = try newState(vm, b);
    fiber.* = .{ .owner = owner, .thread = t };
    scheduler.fibers.append(scheduler.allocator, fiber) catch return error.OutOfMemory;
    errdefer _ = scheduler.fibers.pop();
    try spawn(vm, scheduler, t, runFiber, "Fiber");
    object.native_fiber = fiber;
    return finish(vm, receiver_idx, .{ .object = object });
}

fn fiberCall(vm: *VM, object: *value.Object, fiber: *threads.Fiber, name: []const u8, args: []const Value, receiver_idx: usize) Error!bool {
    _ = object;
    if (std.mem.eql(u8, name, "alive?")) {
        if (args.len != 0) return error.ArityMismatch;
        return finish(vm, receiver_idx, .{ .boolean = fiber.state != .dead });
    }
    if (!std.mem.eql(u8, name, "resume")) return false;
    const caller = try currentThread(vm);
    if (caller != fiber.owner) return raise(vm, "FiberError", "fiber called across threads");
    if (fiber.state == .running) return raise(vm, "FiberError", "double resume");
    if (fiber.state == .dead) return raise(vm, "FiberError", "dead fiber called");
    if (fiber.state == .created) fiber.thread.args = vm.allocator.dupe(Value, args) catch return error.OutOfMemory;
    const input = try packed_(vm, args);
    const scheduler = fiber.thread.scheduler;
    scheduler.fiberHandoff(fiber, .running, input);
    if (scheduler.fiberWait(caller, fiber, .suspended) == .killed) return error.ThreadKilled;
    if (fiber.state == .dead) return finish(vm, receiver_idx, try threadOutcome(vm, fiber.thread));
    return finish(vm, receiver_idx, fiber.value);
}

//--------------------------------------------------------------------------
// Ractor
//--------------------------------------------------------------------------

/// A Ractor has two mailboxes: messages sent to it and values it yields to
/// callers. Both are touched under the scheduler lock, which also wakes
/// receivers when a message arrives or the Ractor finishes.
const Actor = struct {
    object: *value.Object,
    thread: *threads.Thread,
    inbox: std.ArrayList(Value) = .empty,
    outbox: std.ArrayList(Value) = .empty,
    result_taken: bool = false,
};

const ActorReady = struct {
    actor: *Actor,
    outgoing: bool,
    pub fn ready(self: ActorReady) bool {
        return if (self.outgoing)
            self.actor.outbox.items.len > 0 or self.actor.thread.finished
        else
            self.actor.inbox.items.len > 0 or self.actor.thread.finished;
    }
};

/// Copy a message: Integers, Floats, Strings, Symbols, `nil`, booleans,
/// Arrays and Hashes of those, and Ractors. Repeated references become
/// independent copies and cycles are rejected, so no mutable array, hash or
/// string can be reached by both sides of a transfer.
fn copyMessage(vm: *VM, val: Value, seen: *std.AutoHashMap(usize, void), depth: usize) Error!Value {
    if (depth > 64) return isolation(vm, "message is too deeply nested");
    switch (val) {
        .nil, .boolean, .integer, .float, .symbol => return val,
        .string => |s| return .{ .string = try vm.internString(s) },
        .array => |items| {
            const address = @intFromPtr(items);
            if (seen.contains(address)) return isolation(vm, "cyclic messages cannot be sent");
            seen.put(address, {}) catch return error.OutOfMemory;
            defer _ = seen.remove(address);
            const copy = array_mod.create(vm.allocator) catch return error.OutOfMemory;
            for (items.items) |item| copy.append(vm.allocator, try copyMessage(vm, item, seen, depth + 1)) catch return error.OutOfMemory;
            return .{ .array = copy };
        },
        .hash => |table| {
            const address = @intFromPtr(table);
            if (seen.contains(address)) return isolation(vm, "cyclic messages cannot be sent");
            seen.put(address, {}) catch return error.OutOfMemory;
            defer _ = seen.remove(address);
            const copy = hash_mod.create(vm.allocator) catch return error.OutOfMemory;
            var iter = table.entries.iterator();
            while (iter.next()) |entry| {
                const key = vm.allocator.dupe(u8, entry.key_ptr.*) catch return error.OutOfMemory;
                copy.entries.put(vm.allocator, key, try copyMessage(vm, entry.value_ptr.*, seen, depth + 1)) catch return error.OutOfMemory;
            }
            return .{ .hash = copy };
        },
        .object => |object| if (object.native_actor != null) return val,
        else => {},
    }
    return isolation(vm, "message contains an unshareable object");
}

fn copyOf(vm: *VM, val: Value) Error!Value {
    var seen = std.AutoHashMap(usize, void).init(vm.allocator);
    defer seen.deinit();
    return copyMessage(vm, val, &seen, 0);
}

fn currentActor(vm: *VM) Error!*Actor {
    const t = try currentThread(vm);
    return @ptrCast(@alignCast(t.actor orelse return isolation(vm, "current thread is not a Ractor")));
}

fn ractorClassCall(vm: *VM, name: []const u8, args: []const Value, receiver_idx: usize, block: ?*value.Closure) Error!bool {
    const is = struct {
        fn m(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.m;
    const scheduler = try ensureScheduler(vm);
    if (is(name, "new")) {
        const b = block orelse return threadError(vm, "must be called with a block");
        const copies = vm.allocator.alloc(Value, args.len) catch return error.OutOfMemory;
        for (args, 0..) |arg, i| copies[i] = try copyOf(vm, arg);
        const object = try vm.allocateObject(try vm.builtinClass("Ractor"));
        const actor = vm.allocator.create(Actor) catch return error.OutOfMemory;
        const t = vm.allocator.create(threads.Thread) catch return error.OutOfMemory;
        actor.* = .{ .object = object, .thread = t };
        // The block runs with no frame of its own to reach the locals of: an
        // attempt to use them raises `Ractor::IsolationError`.
        const state = vm.allocator.create(ThreadState) catch return error.OutOfMemory;
        state.* = .{};
        t.* = .{ .scheduler = scheduler, .object = object, .block = b.*, .args = copies, .writer = vm.writer, .actor = actor, .vm_state = state };
        object.native_actor = actor;
        object.native_actor_deinit = noDeinit;
        try spawn(vm, scheduler, t, runThread, "Ractor");
        return finish(vm, receiver_idx, .{ .object = object });
    }
    if (is(name, "current")) {
        if (args.len != 0) return error.ArityMismatch;
        return finish(vm, receiver_idx, .{ .object = (try currentActor(vm)).object });
    }
    if (is(name, "yield")) {
        const actor = try currentActor(vm);
        try expectArity(args, 1, 1);
        const message = try copyOf(vm, args[0]);
        _ = scheduler.lockState();
        const appended = actor.outbox.append(vm.allocator, message);
        scheduler.unlockState();
        appended catch return error.OutOfMemory;
        scheduler.notify();
        return finish(vm, receiver_idx, args[0]);
    }
    if (is(name, "receive")) {
        const actor = try currentActor(vm);
        if (args.len != 0) return error.ArityMismatch;
        const t = try currentThread(vm);
        if (scheduler.block(t, ActorReady{ .actor = actor, .outgoing = false }, null, .interruptible) == .killed) return error.ThreadKilled;
        _ = scheduler.lockState();
        const message = actor.inbox.orderedRemove(0);
        scheduler.unlockState();
        return finish(vm, receiver_idx, message);
    }
    return false;
}

fn actorCall(vm: *VM, object: *value.Object, actor: *Actor, name: []const u8, args: []const Value, receiver_idx: usize) Error!bool {
    const scheduler = actor.thread.scheduler;
    const is = struct {
        fn m(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.m;
    if (is(name, "send") or is(name, "<<")) {
        try expectArity(args, 1, 1);
        const message = try copyOf(vm, args[0]);
        _ = scheduler.lockState();
        if (actor.thread.finished) {
            scheduler.unlockState();
            return isolation(vm, "cannot send to a finished Ractor");
        }
        const appended = actor.inbox.append(vm.allocator, message);
        scheduler.unlockState();
        appended catch return error.OutOfMemory;
        scheduler.notify();
        return finish(vm, receiver_idx, .{ .object = object });
    }
    if (is(name, "take")) {
        if (args.len != 0) return error.ArityMismatch;
        const self = try currentThread(vm);
        if (self == actor.thread) return isolation(vm, "a Ractor cannot take from itself");
        if (scheduler.block(self, ActorReady{ .actor = actor, .outgoing = true }, null, .interruptible) == .killed) return error.ThreadKilled;
        _ = scheduler.lockState();
        if (actor.outbox.items.len > 0) {
            const message = actor.outbox.orderedRemove(0);
            scheduler.unlockState();
            return finish(vm, receiver_idx, message);
        }
        if (actor.result_taken) {
            scheduler.unlockState();
            return isolation(vm, "the Ractor's result was already taken");
        }
        actor.result_taken = true;
        scheduler.unlockState();
        return finish(vm, receiver_idx, try copyOf(vm, try threadOutcome(vm, actor.thread)));
    }
    if (is(name, "alive?")) {
        if (args.len != 0) return error.ArityMismatch;
        return finish(vm, receiver_idx, .{ .boolean = actor.thread.alive() });
    }
    return false;
}
