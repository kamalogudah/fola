//! OS threads for the tree-walking interpreter: `Thread`, `Mutex`, fibers, and
//! the scheduling underneath them. `eval.zig` maps the Ruby methods onto
//! these primitives.
//!
//! Every `Thread` runs on its own OS thread, but the evaluator, its
//! allocator, and its values aren't thread-safe, so the threads take turns
//! holding a global interpreter lock (the GIL), as in CRuby. Threads get
//! the GIL in the order they asked for it, each woken alone when its turn
//! comes, and the holder hands it on:
//!
//!   - at a checkpoint (`checkpoint()`, called before each node `eval()`
//!     evaluates) once it has run a `quantum` of checkpoints while another
//!     thread was waiting, so a busy thread can't starve the rest;
//!   - while it blocks (`block()`: `join`, `sleep`, a contended `Mutex`),
//!     during which it holds no GIL at all;
//!   - on `Thread.pass`.
//!
//! The root scope's per-execution state (the exception being raised, the
//! `throw` in flight, ...) belongs to whichever thread holds the GIL, so
//! each thread saves it on handing the GIL on and restores it on taking the
//! GIL back.
//!
//! Blocked threads wait on one condition variable (`changed`) under the
//! scheduler's `lock`, re-checking what they wait for whenever it's
//! broadcast; anything
//! a blocked thread waits on (a thread finishing, a mutex's owner, a kill
//! or wakeup request) changes only under that lock, followed by a
//! broadcast.

const std = @import("std");
const value = @import("value");
const env_mod = @import("env.zig");
const gc_heap = @import("gc_heap.zig");
const Value = value.Value;
const Environment = env_mod.Environment;

const builtin = @import("builtin");

/// Whether `Thread.new` can start OS threads. WASI modules run on a single
/// thread: there the GIL primitives are no-ops and spawning fails.
pub const supported = !builtin.single_threaded and builtin.os.tag != .wasi;

const c = if (supported) std.c else SingleThreaded;

extern "c" fn clock_gettime(clk_id: std.c.clockid_t, tp: *std.c.timespec) c_int;

/// The pthread surface the scheduler uses, for a host with one thread.
/// Nothing can contend for a lock or signal a condition, so waiting with
/// no deadline means nothing will ever wake the thread.
const SingleThreaded = struct {
    const timespec = std.c.timespec;
    const E = std.c.E;
    const pthread_mutex_t = struct {};
    const pthread_cond_t = struct {};
    fn pthread_mutex_lock(_: *pthread_mutex_t) E {
        return .SUCCESS;
    }
    fn pthread_mutex_unlock(_: *pthread_mutex_t) E {
        return .SUCCESS;
    }
    fn pthread_cond_signal(_: *pthread_cond_t) E {
        return .SUCCESS;
    }
    fn pthread_cond_broadcast(_: *pthread_cond_t) E {
        return .SUCCESS;
    }
    fn pthread_cond_wait(_: *pthread_cond_t, _: *pthread_mutex_t) E {
        @panic("deadlock: waiting on a condition no other thread can signal");
    }
    /// Sleep until `deadline` (a `CLOCK_REALTIME` time).
    fn pthread_cond_timedwait(_: *pthread_cond_t, _: *pthread_mutex_t, deadline: *const timespec) E {
        var now: timespec = undefined;
        _ = clock_gettime(.REALTIME, &now);
        const left_ns = @as(i64, deadline.sec - now.sec) * std.time.ns_per_s + (deadline.nsec - now.nsec);
        if (left_ns > 0) {
            const wait: timespec = .{ .sec = @intCast(@divTrunc(left_ns, std.time.ns_per_s)), .nsec = @intCast(@rem(left_ns, std.time.ns_per_s)) };
            _ = std.c.nanosleep(&wait, null);
        }
        return .TIMEDOUT;
    }
};

/// Checkpoints a thread runs, while another thread waits for the GIL,
/// before handing the GIL on.
pub const quantum = 2000;

/// Each spawned thread's stack: the evaluator recurses once per nested
/// node, so this matches the main thread's usual 8 MiB with room to spare.
/// Only the pages a thread touches are committed.
pub const stack_size = 32 * 1024 * 1024;

/// The thread running on this OS thread, while it belongs to a scheduler.
/// `null` on an OS thread that never used `Thread`/`Mutex`, which makes
/// `checkpoint()` free for single-threaded programs.
threadlocal var current_thread: ?*Thread = null;

/// The `Thread` running on this OS thread, or null outside the interpreter.
pub fn current() ?*Thread {
    return current_thread;
}

/// Runs Fola threads on OS threads under a global interpreter lock (GIL):
/// one thread evaluates at a time, and the holder hands the lock over every
/// `quantum` ticks or when it blocks.
pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    /// The tree-walker's root scope, whose per-execution state each thread
    /// saves and restores around its turns. `null` for the bytecode VM,
    /// which does that through `hooks`.
    root: ?*Environment,
    /// What a thread saves and restores around its turns when the
    /// interpreter keeps its per-thread state somewhere other than `root`
    /// (see `attach`).
    hooks: ?Hooks = null,
    /// The collected heap the threads share, whose collector must scan the
    /// stacks of the threads that are waiting for their turn. `null` for the
    /// tree-walker, which turns collection off instead (see `attach`).
    heap: ?*gc_heap.Heap = null,
    lock: c.pthread_mutex_t = .{},
    changed: c.pthread_cond_t = .{},
    /// The thread holding the GIL, and the threads waiting for it, first
    /// come first served (linked through `Thread.next_waiter`). Written
    /// under `lock`.
    holder: ?*Thread = null,
    queue_head: ?*Thread = null,
    queue_tail: ?*Thread = null,
    /// How many threads are queued, readable without `lock`.
    waiting: std.atomic.Value(u32) = .init(0),
    /// Checkpoints run since the GIL last changed hands.
    ticks: u32 = 0,
    main: *Thread,
    /// Every thread, in creation order, the main thread first.
    /// Written under `lock` (`destroy()` reads it while blocked).
    threads: std.ArrayList(*Thread) = .empty,
    /// Set once `destroy()` starts: threads spawned after that are killed
    /// straight away.
    shutting_down: bool = false,
    mutexes: std.ArrayList(*Mutex) = .empty,
    fibers: std.ArrayList(*Fiber) = .empty,

    /// Start scheduling on the calling OS thread, which becomes the main
    /// thread (represented by `main_object`) and holds the GIL.
    pub fn create(allocator: std.mem.Allocator, root: ?*Environment, main_object: *value.Object) error{OutOfMemory}!*Scheduler {
        const scheduler = try allocator.create(Scheduler);
        errdefer allocator.destroy(scheduler);
        const main = try allocator.create(Thread);
        errdefer allocator.destroy(main);
        main.* = .{ .scheduler = scheduler, .object = main_object };
        scheduler.* = .{ .allocator = allocator, .root = root, .main = main };
        try scheduler.threads.append(allocator, main);
        scheduler.holder = main;
        current_thread = main;
        return scheduler;
    }

    /// Switch this scheduler to the bytecode VM's way of working: `hooks`
    /// save and restore the VM's per-thread state, and the collector of
    /// `heap` scans each waiting thread's stack (see `gc_heap.ForeignStack`).
    /// Called by the main thread, right after `create`.
    pub fn attach(self: *Scheduler, heap: *gc_heap.Heap, hooks: Hooks) error{OutOfMemory}!void {
        self.hooks = hooks;
        self.heap = heap;
        if (comptime supported) {
            self.main.stack.high = heap.stack_base;
            try heap.addForeignStack(&self.main.stack);
        }
    }

    /// Kill every thread but the main one and wait for them to finish, then
    /// free the scheduler. Called on the main thread, holding the GIL, when
    /// the root scope is torn down — the end of the program, as in Ruby.
    pub fn destroy(self: *Scheduler) void {
        const main = self.main;
        _ = self.lockState();
        self.shutting_down = true;
        for (self.threads.items) |t| {
            if (t != main and !t.finished) t.kill_requested = true;
        }
        self.unlockState();
        _ = c.pthread_cond_broadcast(&self.changed);
        _ = self.block(main, AllFinished{ .scheduler = self }, null, .uninterruptible);
        for (self.threads.items) |t| {
            if (t == main) continue;
            t.joinOs();
            if (comptime supported) if (self.heap) |heap| heap.removeForeignStack(&t.stack);
            t.deinit(self.allocator);
            self.allocator.destroy(t);
        }
        if (comptime supported) if (self.heap) |heap| heap.removeForeignStack(&main.stack);
        for (self.mutexes.items) |m| self.allocator.destroy(m);
        for (self.fibers.items) |fiber| self.allocator.destroy(fiber);
        self.threads.deinit(self.allocator);
        self.mutexes.deinit(self.allocator);
        self.fibers.deinit(self.allocator);
        main.deinit(self.allocator);
        self.allocator.destroy(main);
        current_thread = null;
        self.allocator.destroy(self);
    }

    /// Take the lock guarding the scheduler's shared state; returns `self` for
    /// chaining. Pair with `unlockState`.
    pub fn lockState(self: *Scheduler) *Scheduler {
        _ = c.pthread_mutex_lock(&self.lock);
        return self;
    }

    /// Release the lock taken by `lockState`.
    pub fn unlockState(self: *Scheduler) void {
        _ = c.pthread_mutex_unlock(&self.lock);
    }

    /// Wait for the GIL and take it as `t`.
    fn acquire(self: *Scheduler, t: *Thread) void {
        _ = self.lockState();
        if (self.holder == null) {
            self.holder = t;
        } else {
            t.next_waiter = null;
            if (self.queue_tail) |tail| tail.next_waiter = t else self.queue_head = t;
            self.queue_tail = t;
            _ = self.waiting.fetchAdd(1, .monotonic);
            // `release()` makes `t` the holder before signalling it.
            while (self.holder != t) _ = c.pthread_cond_wait(&t.turn, &self.lock);
        }
        self.unlockState();
        self.ticks = 0;
        current_thread = t;
        if (comptime supported) if (self.heap) |heap| {
            // `t` runs now: the collector scans its stack as the running one.
            @atomicStore(bool, &t.stack.parked, false, .release);
            heap.stack_base = t.stack.high;
        };
        if (self.root) |root| t.restore(root);
        if (self.hooks) |hooks| hooks.restore(hooks.context, t);
    }

    /// Record where `t`'s live stack lies, with its registers, for the
    /// collector that runs while `t` waits (see `gc_heap.ForeignStack`).
    /// Inline, so the registers are spilled into the frame of the function
    /// that goes on to wait, which stays live until `t` runs again.
    inline fn park(self: *Scheduler, t: *Thread) void {
        if (comptime !supported) return;
        if (self.heap == null) return;
        var spill: gc_heap.RegisterSpill align(16) = undefined;
        gc_heap.spillRegisters(&spill);
        t.stack.low = @intFromPtr(&spill);
        @atomicStore(bool, &t.stack.parked, true, .release);
    }

    /// Hand the GIL on, as `handOff`, after parking `t` for the collector.
    /// Inline: see `park`.
    inline fn release(self: *Scheduler, t: *Thread) void {
        self.park(t);
        self.handOff(t);
    }

    /// Hand the GIL to the first thread waiting for it, if any; `t` holds it.
    fn handOff(self: *Scheduler, t: *Thread) void {
        if (self.root) |root| t.save(root);
        if (self.hooks) |hooks| hooks.save(hooks.context, t);
        _ = self.lockState();
        defer self.unlockState();
        const next = self.queue_head orelse {
            self.holder = null;
            return;
        };
        self.queue_head = next.next_waiter;
        if (self.queue_head == null) self.queue_tail = null;
        _ = self.waiting.fetchSub(1, .monotonic);
        self.holder = next;
        _ = c.pthread_cond_signal(&next.turn);
    }

    /// `Thread.pass`: let the threads waiting for the GIL run first.
    pub fn pass(self: *Scheduler, t: *Thread) void {
        if (self.waiting.load(.monotonic) == 0) return;
        self.release(t);
        self.acquire(t);
    }

    /// Before each node `t` evaluates: hand the GIL on once `t` has had its
    /// quantum, and stop `t` if it has been killed.
    pub fn checkpoint(self: *Scheduler, t: *Thread) error{ThreadKilled}!void {
        if (self.waiting.load(.monotonic) > 0) {
            self.ticks += 1;
            if (self.ticks >= quantum) self.pass(t);
        }
        if (t.kill_requested and !t.dying) {
            t.dying = true;
            return error.ThreadKilled;
        }
    }

    /// Whether a blocking wait can be ended by `Thread#kill`.
    pub const Interrupt = enum {
        /// `Thread#kill` ends the wait (`sleep`, `join`, `Mutex#lock`).
        interruptible,
        /// Only `condition` ends the wait (shutting down).
        uninterruptible,
    };

    /// Why `block()` returned. On `.killed`, the blocked thread should unwind
    /// with `error.ThreadKilled`.
    pub const Wake = enum { ready, timed_out, killed };

    /// Block `t` (which holds the GIL) without the GIL until
    /// `condition.ready()` — checked under the scheduler's lock — answers
    /// `true`, `deadline` (a `CLOCK_REALTIME` time) passes, or `t` is killed.
    pub fn block(self: *Scheduler, t: *Thread, condition: anytype, deadline: ?c.timespec, interrupt: Interrupt) Wake {
        var cond = condition;
        t.blocked = true;
        self.release(t);
        _ = self.lockState();
        const wake: Wake = while (true) {
            if (interrupt == .interruptible and t.kill_requested and !t.dying) {
                t.dying = true;
                break .killed;
            }
            if (cond.ready()) break .ready;
            if (deadline) |*until| {
                if (c.pthread_cond_timedwait(&self.changed, &self.lock, until) == .TIMEDOUT) {
                    break if (cond.ready()) .ready else .timed_out;
                }
            } else {
                _ = c.pthread_cond_wait(&self.changed, &self.lock);
            }
        };
        self.unlockState();
        self.acquire(t);
        t.blocked = false;
        return wake;
    }

    /// Start `t` on a new OS thread, running `run(t)` while holding the GIL.
    pub fn spawn(self: *Scheduler, t: *Thread, comptime run: fn (*Thread) void) error{ OutOfMemory, SpawnFailed }!void {
        try self.threads.ensureUnusedCapacity(self.allocator, 1);
        _ = self.lockState();
        if (comptime supported) if (self.heap) |heap| heap.addForeignStack(&t.stack) catch {
            self.unlockState();
            return error.OutOfMemory;
        };
        self.threads.appendAssumeCapacity(t);
        if (self.shutting_down) t.kill_requested = true;
        self.unlockState();
        errdefer {
            _ = self.lockState();
            _ = self.threads.pop();
            self.unlockState();
            if (comptime supported) if (self.heap) |heap| heap.removeForeignStack(&t.stack);
        }
        if (!supported) return error.SpawnFailed;
        t.os_thread = std.Thread.spawn(.{ .stack_size = stack_size }, entry, .{ t, run }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SpawnFailed,
        };
    }

    fn entry(t: *Thread, comptime run: fn (*Thread) void) void {
        const self = t.scheduler;
        if (comptime supported) if (self.heap != null) {
            t.stack.high = gc_heap.threadStackBase() orelse @frameAddress() + 4096;
        };
        self.park(t);
        self.acquire(t);
        run(t);
        t.dying = true;
        // A thread that dies holding mutexes releases them, so their waiters
        // don't block forever.
        _ = self.lockState();
        for (t.held.items) |m| m.owner = null;
        t.held.clearRetainingCapacity();
        t.finished = true;
        self.unlockState();
        _ = c.pthread_cond_broadcast(&self.changed);
        // Its stack holds nothing the program can still reach.
        self.handOff(t);
        current_thread = null;
    }

    /// `Mutex.new`.
    pub fn newMutex(self: *Scheduler) error{OutOfMemory}!*Mutex {
        const m = try self.allocator.create(Mutex);
        errdefer self.allocator.destroy(m);
        m.* = .{};
        try self.mutexes.append(self.allocator, m);
        return m;
    }

    /// Ask `target` to stop: at its next checkpoint, or right away if it's
    /// blocked.
    pub fn kill(self: *Scheduler, target: *Thread) void {
        _ = self.lockState();
        if (!target.finished) target.kill_requested = true;
        self.unlockState();
        _ = c.pthread_cond_broadcast(&self.changed);
    }

    /// `Thread#wakeup`: end `target`'s `sleep`.
    pub fn wakeup(self: *Scheduler, target: *Thread) void {
        _ = self.lockState();
        target.wakeup_pending = true;
        self.unlockState();
        _ = c.pthread_cond_broadcast(&self.changed);
    }

    /// `Thread#join`: block `t` until `target` finishes, or until `deadline`.
    /// The OS thread is reaped once it has.
    pub fn join(self: *Scheduler, t: *Thread, target: *Thread, deadline: ?c.timespec) Wake {
        const wake = self.block(t, Finished{ .thread = target }, deadline, .interruptible);
        if (wake == .ready) target.joinOs();
        return wake;
    }

    /// `sleep`: block `t` until `deadline` (forever when `null`), a
    /// `Thread#wakeup`, or a kill.
    pub fn sleep(self: *Scheduler, t: *Thread, deadline: ?c.timespec) Wake {
        return self.block(t, WokenUp{ .thread = t }, deadline, .interruptible);
    }

    /// `Mutex#lock`, once `m` is known not to be `t`'s already.
    pub fn lockMutex(self: *Scheduler, t: *Thread, m: *Mutex) error{ OutOfMemory, ThreadKilled }!void {
        try t.held.ensureUnusedCapacity(self.allocator, 1);
        if (!self.tryLockMutex(t, m)) {
            if (self.block(t, Claim{ .thread = t, .mutex = m }, null, .interruptible) == .killed) return error.ThreadKilled;
        }
    }

    /// `Mutex#try_lock`: whether `t` took `m`.
    pub fn tryLockMutex(self: *Scheduler, t: *Thread, m: *Mutex) bool {
        t.held.ensureUnusedCapacity(self.allocator, 1) catch return false;
        _ = self.lockState();
        defer self.unlockState();
        return (Claim{ .thread = t, .mutex = m }).ready();
    }

    /// The thread holding `m`, if any.
    pub fn ownerOf(self: *Scheduler, m: *Mutex) ?*Thread {
        _ = self.lockState();
        defer self.unlockState();
        return m.owner;
    }

    /// `Mutex#unlock`, once `m` is known to be `t`'s.
    pub fn unlockMutex(self: *Scheduler, t: *Thread, m: *Mutex) void {
        _ = self.lockState();
        m.owner = null;
        for (t.held.items, 0..) |held, i| {
            if (held == m) {
                _ = t.held.swapRemove(i);
                break;
            }
        }
        self.unlockState();
        _ = c.pthread_cond_broadcast(&self.changed);
    }

    /// Wake threads whose queue or condition-variable predicate may have changed.
    pub fn notify(self: *Scheduler) void {
        _ = c.pthread_cond_broadcast(&self.changed);
    }

    /// Changes a fiber's handoff state under the same lock used by block().
    pub fn fiberHandoff(self: *Scheduler, fiber: *Fiber, state: Fiber.State, value_in: Value) void {
        _ = self.lockState();
        fiber.state = state;
        fiber.value = value_in;
        self.unlockState();
        self.notify();
    }

    /// Block `t` until `fiber` reaches `wanted` (`running`, or, for any other
    /// state, suspended or dead).
    pub fn fiberWait(self: *Scheduler, t: *Thread, fiber: *Fiber, wanted: Fiber.State) Wake {
        return self.block(t, FiberReady{ .fiber = fiber, .wanted = wanted }, null, .interruptible);
    }

    // What `block()` waits for; `ready()` runs under the scheduler's lock.

    const Finished = struct {
        thread: *Thread,
        fn ready(self: Finished) bool {
            return self.thread.finished;
        }
    };

    const AllFinished = struct {
        scheduler: *Scheduler,
        fn ready(self: AllFinished) bool {
            for (self.scheduler.threads.items) |t| {
                if (t != self.scheduler.main and !t.finished) return false;
            }
            return true;
        }
    };

    const WokenUp = struct {
        thread: *Thread,
        fn ready(self: WokenUp) bool {
            if (!self.thread.wakeup_pending) return false;
            self.thread.wakeup_pending = false;
            return true;
        }
    };

    /// Takes the mutex when it's free.
    const Claim = struct {
        thread: *Thread,
        mutex: *Mutex,
        fn ready(self: Claim) bool {
            if (self.mutex.owner != null) return false;
            self.mutex.owner = self.thread;
            self.thread.held.appendAssumeCapacity(self.mutex);
            return true;
        }
    };

    const FiberReady = struct {
        fiber: *Fiber,
        wanted: Fiber.State,
        fn ready(self: FiberReady) bool {
            return if (self.wanted == .running)
                self.fiber.state == .running
            else
                self.fiber.state == .suspended or self.fiber.state == .dead;
        }
    };
};

/// A `Fiber`: a coroutine run on its own OS thread, handing control back and
/// forth with its owner through the scheduler.
pub const Fiber = struct {
    /// Where a fiber is in its life: not yet resumed, running, yielded, or finished.
    pub const State = enum { created, running, suspended, dead };
    owner: *Thread,
    thread: *Thread,
    state: State = .created,
    value: Value = .{ .nil = {} },
};

/// A `Thread`, including the main one.
pub const Thread = struct {
    scheduler: *Scheduler,
    /// The Ruby `Thread` object.
    object: *value.Object,
    /// The block the thread runs and the arguments `Thread.new` passed it.
    /// Unused by the main thread.
    block: value.Closure = undefined,
    args: []const Value = &.{},
    writer: *std.Io.Writer = undefined,
    os_thread: ?std.Thread = null,
    /// The block's value, once it returns.
    result: Value = .{ .nil = {} },
    /// The error the block ended with (other than a kill), which `join`
    /// re-raises.
    failure: ?anyerror = null,
    /// The exception the block raised, when `failure` is
    /// `error.RaisedException`.
    exception: Value = .{ .nil = {} },
    /// Ended by `Thread#kill` rather than by its block returning or raising.
    killed: bool = false,
    /// Written under the scheduler's lock (see the module comment).
    finished: bool = false,
    kill_requested: bool = false,
    wakeup_pending: bool = false,
    /// Unwinding after a kill, so later checkpoints let it finish.
    dying: bool = false,
    /// Waiting in `Scheduler.block()`, for `Thread#status`.
    blocked: bool = false,
    name: Value = .{ .nil = {} },
    /// `Thread#[]` (fiber-local in Ruby) and `Thread#thread_variable_get`,
    /// keyed by name.
    locals: std.StringArrayHashMapUnmanaged(Value) = .empty,
    variables: std.StringArrayHashMapUnmanaged(Value) = .empty,
    /// The mutexes the thread holds, released if it dies holding them.
    held: std.ArrayList(*Mutex) = .empty,
    saved: Saved = .{},
    /// The bytecode VM's per-thread state (see `Scheduler.attach`).
    vm_state: ?*anyopaque = null,
    /// Where this OS thread's stack is while it waits for its turn.
    stack: gc_heap.ForeignStack = .{},
    /// Signalled when the thread gets the GIL, and the next thread waiting
    /// for it after this one.
    turn: c.pthread_cond_t = .{},
    next_waiter: ?*Thread = null,
    fiber: ?*Fiber = null,
    /// Non-null while this thread executes an actor block.
    actor: ?*anyopaque = null,

    /// The root scope's per-execution state, while another thread holds the
    /// GIL.
    const Saved = struct {
        pending_exception: Value = .{ .nil = {} },
        pending_return_target: ?*Value = null,
        pending_throw_tag: ?Value = null,
        pending_throw_value: Value = .{ .nil = {} },
        last_status: Value = .{ .nil = {} },
    };

    fn save(self: *Thread, root: *Environment) void {
        self.saved = .{
            .pending_exception = root.pending_exception,
            .pending_return_target = root.pending_return_target,
            .pending_throw_tag = root.pending_throw_tag,
            .pending_throw_value = root.pending_throw_value,
            .last_status = root.last_status,
        };
    }

    fn restore(self: *Thread, root: *Environment) void {
        root.pending_exception = self.saved.pending_exception;
        root.pending_return_target = self.saved.pending_return_target;
        root.pending_throw_tag = self.saved.pending_throw_tag;
        root.pending_throw_value = self.saved.pending_throw_value;
        root.last_status = self.saved.last_status;
    }

    fn joinOs(self: *Thread) void {
        if (self.os_thread) |os_thread| os_thread.join();
        self.os_thread = null;
    }

    fn deinit(self: *Thread, allocator: std.mem.Allocator) void {
        for (self.locals.keys()) |key| allocator.free(key);
        for (self.variables.keys()) |key| allocator.free(key);
        self.locals.deinit(allocator);
        self.variables.deinit(allocator);
        self.held.deinit(allocator);
        if (self != self.scheduler.main) allocator.free(self.args);
    }

    /// `Thread#alive?`: whether the thread hasn't finished.
    pub fn alive(self: *const Thread) bool {
        return !self.finished;
    }
};

/// How the bytecode VM swaps per-thread state when the GIL changes hands:
/// `save` runs on the thread giving the GIL up, `restore` on the thread
/// that has just taken it.
pub const Hooks = struct {
    context: *anyopaque,
    save: *const fn (context: *anyopaque, thread: *Thread) void,
    restore: *const fn (context: *anyopaque, thread: *Thread) void,
};

/// A `Mutex`.
pub const Mutex = struct {
    /// Written under the scheduler's lock.
    owner: ?*Thread = null,
};

/// The `CLOCK_REALTIME` time `seconds` from now, for `Scheduler.block()`.
pub fn deadlineAfter(seconds: f64) c.timespec {
    var now: c.timespec = undefined;
    _ = clock_gettime(.REALTIME, &now);
    const clamped = std.math.clamp(seconds, 0, 1e9);
    const whole: isize = @intFromFloat(@floor(clamped));
    var sec = now.sec + whole;
    var nsec = now.nsec + @as(isize, @intFromFloat((clamped - @floor(clamped)) * 1e9));
    if (nsec >= std.time.ns_per_s) {
        sec += 1;
        nsec -= std.time.ns_per_s;
    }
    return .{ .sec = sec, .nsec = nsec };
}

/// A `CLOCK_MONOTONIC` reading, for timing a `sleep`.
pub fn monotonicNow() c.timespec {
    var now: c.timespec = undefined;
    _ = clock_gettime(.MONOTONIC, &now);
    return now;
}

/// Seconds elapsed since the `monotonicNow()` reading `start`.
pub fn secondsSince(start: c.timespec) f64 {
    const now = monotonicNow();
    return @as(f64, @floatFromInt(now.sec - start.sec)) + @as(f64, @floatFromInt(now.nsec - start.nsec)) / 1e9;
}
