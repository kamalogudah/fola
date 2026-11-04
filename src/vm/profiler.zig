//! The built-in profiler behind `require 'profile'` (`Profile.start`,
//! `Profile.stop`, `Profile.print_report`).
//!
//! While a profile runs, the evaluator reports four kinds of events here:
//!
//! - **Calls.** `enter`/`exit` bracket every user-defined method and block
//!   invocation, keeping a shadow call stack. Each frame records when it
//!   started and how long its callees took, so on exit the frame's function
//!   gets exact call counts, *self* time (excluding callees) and *total* time
//!   (including them; counted once per outermost activation, so recursion
//!   isn't double-counted).
//! - **Ticks.** `tick` runs once per evaluated AST node. Every
//!   `check_every` ticks it reads the monotonic clock, and once `interval_ns`
//!   has passed since the last sample it records the current shadow stack: a
//!   *sample*. Samples give the statistical CPU profile (which functions are
//!   on the stack, and on top of it, most often) and the collapsed stacks a
//!   flame graph is drawn from (`stacks`).
//! - **Allocations.** `noteAlloc` counts every allocation the runtime heap
//!   makes, attributing bytes to the function on top of the shadow stack.
//! - **Objects.** `noteObject` counts instances created, by class name: the
//!   object allocation histogram.
//!
//! Builtin methods (`Array#each`, `String#+`, ...) aren't frames of their own:
//! their time and allocations count towards the Fola method that called them.
//!
//! Only the thread that called `start` is profiled. The profiler's own
//! bookkeeping is allocated from `backing`, never the runtime heap, so
//! tracking an allocation can't allocate through the tracked heap.
//!
//! The hot-path hooks (`tick`, `noteAlloc`, `noteObject`, `enter`) are inline
//! checks of one global flag, so programs that never profile pay a load and a
//! branch.

const std = @import("std");
const builtin = @import("builtin");
const wasi = @import("wasi.zig");

/// Where the profiler's own tables live. Not the runtime heap (see above).
pub var backing: std.mem.Allocator = default_backing;
/// The single-threaded (browser/WASI) builds have no `smp_allocator`.
const default_backing = if (builtin.single_threaded) std.heap.c_allocator else std.heap.smp_allocator;

/// Default sampling interval: 1 ms.
pub const default_interval_ns: u64 = std.time.ns_per_ms;
/// How many `tick`s pass between clock reads.
const check_every: u32 = 64;
/// The label of the frame at the bottom of every stack: code running outside
/// any profiled method (or in the method `Profile.start` was called from).
pub const root_label = "<main>";

/// Set while a profile is running. Read (without synchronization) by the
/// hooks on every thread; only the owning thread records anything.
var enabled: bool = false;
/// Whether this thread is the one being profiled.
threadlocal var owner: bool = false;

var state: ?*State = null;
/// Bumped by every `start` and `stop`, so an `exit` for a frame entered in an
/// earlier profile (or before this one started) is ignored.
var session: u32 = 0;

pub const Error = error{ OutOfMemory, AlreadyRunning };

pub const FunctionStats = struct {
    label: []const u8,
    calls: u64 = 0,
    self_ns: u64 = 0,
    total_ns: u64 = 0,
    /// Samples taken with this function on top of the stack.
    self_samples: u64 = 0,
    /// Samples taken with this function anywhere on the stack.
    total_samples: u64 = 0,
    alloc_count: u64 = 0,
    alloc_bytes: u64 = 0,
    /// Activations currently on the stack (more than one when recursing).
    depth: u32 = 0,
    /// The last sample that counted this function in `total_samples`, so a
    /// recursive function counts once per sample.
    last_sample: u64 = 0,
};

const Frame = struct {
    function: u32,
    start_ns: u64,
    child_ns: u64 = 0,
};

pub const State = struct {
    interval_ns: u64,
    start_ns: u64,
    stop_ns: u64 = 0,
    running: bool = true,
    functions: std.ArrayList(FunctionStats) = .empty,
    /// `enter` key (a method or block's identity) -> `functions` index.
    by_key: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    /// Label -> `functions` index, so methods redefined under the same name
    /// (or blocks sharing a line) share one entry.
    by_label: std.StringHashMapUnmanaged(u32) = .empty,
    stack: std.ArrayList(Frame) = .empty,
    /// Collapsed stacks (`<main>;Object#a;Object#b`) -> sample count: the
    /// input of a flame graph.
    stacks: std.StringArrayHashMapUnmanaged(u64) = .empty,
    /// Class name -> instances created.
    objects: std.StringArrayHashMapUnmanaged(u64) = .empty,
    samples: u64 = 0,
    alloc_count: u64 = 0,
    alloc_bytes: u64 = 0,
    countdown: u32 = check_every,
    next_sample_ns: u64,
    /// Scratch space for building a collapsed stack.
    key_buffer: std.ArrayList(u8) = .empty,

    fn deinit(self: *State) void {
        const a = backing;
        for (self.functions.items) |f| a.free(f.label);
        self.functions.deinit(a);
        self.by_key.deinit(a);
        self.by_label.deinit(a);
        self.stack.deinit(a);
        for (self.stacks.keys()) |k| a.free(k);
        self.stacks.deinit(a);
        for (self.objects.keys()) |k| a.free(k);
        self.objects.deinit(a);
        self.key_buffer.deinit(a);
    }

    /// Wall-clock time the profile covered.
    pub fn elapsedNs(self: *const State) u64 {
        const end = if (self.running) now() else self.stop_ns;
        return end -| self.start_ns;
    }

    fn functionFor(self: *State, label: []const u8) error{OutOfMemory}!u32 {
        if (self.by_label.get(label)) |index| return index;
        const owned = try backing.dupe(u8, label);
        errdefer backing.free(owned);
        const index: u32 = @intCast(self.functions.items.len);
        try self.functions.append(backing, .{ .label = owned });
        errdefer _ = self.functions.pop();
        try self.by_label.put(backing, owned, index);
        return index;
    }

    fn push(self: *State, function: u32, at: u64) error{OutOfMemory}!void {
        try self.stack.append(backing, .{ .function = function, .start_ns = at });
        const f = &self.functions.items[function];
        f.calls += 1;
        f.depth += 1;
    }

    fn pop(self: *State, at: u64) void {
        const frame = self.stack.pop() orelse return;
        const elapsed = at -| frame.start_ns;
        const f = &self.functions.items[frame.function];
        f.self_ns += elapsed -| frame.child_ns;
        f.depth -= 1;
        // Only the outermost activation of a recursive function adds to its
        // total, or nested activations would be counted again.
        if (f.depth == 0) f.total_ns += elapsed;
        if (self.stack.items.len > 0) self.stack.items[self.stack.items.len - 1].child_ns += elapsed;
    }

    fn top(self: *State) ?*FunctionStats {
        if (self.stack.items.len == 0) return null;
        return &self.functions.items[self.stack.items[self.stack.items.len - 1].function];
    }

    fn sample(self: *State) void {
        self.samples += 1;
        const sample_id = self.samples;
        self.key_buffer.clearRetainingCapacity();
        for (self.stack.items, 0..) |frame, i| {
            const f = &self.functions.items[frame.function];
            if (f.last_sample != sample_id) {
                f.last_sample = sample_id;
                f.total_samples += 1;
            }
            if (i > 0) self.key_buffer.append(backing, ';') catch return;
            self.key_buffer.appendSlice(backing, f.label) catch return;
        }
        if (self.top()) |f| f.self_samples += 1;
        const entry = self.stacks.getOrPut(backing, self.key_buffer.items) catch return;
        if (!entry.found_existing) {
            entry.key_ptr.* = backing.dupe(u8, self.key_buffer.items) catch {
                self.stacks.swapRemoveAt(entry.index);
                return;
            };
            entry.value_ptr.* = 0;
        }
        entry.value_ptr.* += 1;
    }
};

/// Monotonic nanoseconds.
pub fn now() u64 {
    const ns = wasi.clockTime(.monotonic) catch return 0;
    return @intCast(@max(ns, 0));
}

pub const Options = struct {
    interval_ns: u64 = default_interval_ns,
};

/// Start a new profile on the calling thread, discarding the last one's
/// results. `error.AlreadyRunning` if one is running.
pub fn start(options: Options) Error!void {
    if (state) |s| {
        if (s.running) return error.AlreadyRunning;
        reset();
    }
    const s = try backing.create(State);
    errdefer backing.destroy(s);
    const at = now();
    const interval = @max(options.interval_ns, 1);
    s.* = .{ .interval_ns = interval, .start_ns = at, .next_sample_ns = at + interval };
    errdefer s.deinit();
    const root = try s.functionFor(root_label);
    try s.push(root, at);
    session +%= 1;
    state = s;
    owner = true;
    @atomicStore(bool, &enabled, true, .release);
}

/// Stop the running profile, keeping its results for `report`. Frames still
/// on the stack (when stopped inside a method) are closed now. Returns
/// whether a profile was running on this thread.
pub fn stop() bool {
    const s = state orelse return false;
    if (!s.running or !owner) return false;
    @atomicStore(bool, &enabled, false, .release);
    owner = false;
    session +%= 1;
    const at = now();
    while (s.stack.items.len > 0) s.pop(at);
    s.stop_ns = at;
    s.running = false;
    return true;
}

/// Discard the current results (stopping first, if running).
pub fn reset() void {
    _ = stop();
    if (state) |s| {
        s.deinit();
        backing.destroy(s);
    }
    state = null;
}

pub fn isRunning() bool {
    return if (state) |s| s.running else false;
}

/// The current (or last) profile, if any.
pub fn results() ?*const State {
    return state;
}

inline fn active() ?*State {
    if (!@atomicLoad(bool, &enabled, .acquire)) return null;
    if (!owner) return null;
    return state;
}

/// Identifies the frame an `enter` pushed, for the matching `exit`.
pub const Token = struct {
    session: u32,
    depth: u32,
};

/// Enter the function identified by `key` (stable per method or block).
/// `labeler.label(writer)` names it, and is called only the first time a key
/// is seen. Returns the token to pass to `exit`, or `null` when nothing is
/// being profiled.
pub inline fn enter(key: usize, labeler: anytype) ?Token {
    if (!@atomicLoad(bool, &enabled, .monotonic)) return null;
    return enterSlow(key, labeler);
}

fn enterSlow(key: usize, labeler: anytype) ?Token {
    const s = active() orelse return null;
    const function = s.by_key.get(key) orelse blk: {
        var buffer: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        labeler.label(&w) catch {};
        const index = s.functionFor(w.buffered()) catch return null;
        s.by_key.put(backing, key, index) catch return null;
        break :blk index;
    };
    const depth: u32 = @intCast(s.stack.items.len);
    s.push(function, now()) catch return null;
    return .{ .session = session, .depth = depth };
}

/// Leave the frame `token` (from `enter`) names.
pub inline fn exit(token: ?Token) void {
    const t = token orelse return;
    const s = active() orelse return;
    if (t.session != session or s.stack.items.len != t.depth + 1) return;
    s.pop(now());
}

/// Called once per evaluated node: takes a sample when the interval is up.
pub inline fn tick() void {
    if (!@atomicLoad(bool, &enabled, .monotonic)) return;
    tickSlow();
}

fn tickSlow() void {
    const s = active() orelse return;
    s.countdown -= 1;
    if (s.countdown != 0) return;
    s.countdown = check_every;
    const at = now();
    if (at < s.next_sample_ns) return;
    s.next_sample_ns = at + s.interval_ns;
    s.sample();
}

/// Record an allocation of `len` bytes by the runtime heap.
pub inline fn noteAlloc(len: usize) void {
    if (!@atomicLoad(bool, &enabled, .monotonic)) return;
    noteAllocSlow(len);
}

fn noteAllocSlow(len: usize) void {
    const s = active() orelse return;
    s.alloc_count += 1;
    s.alloc_bytes += len;
    if (s.top()) |f| {
        f.alloc_count += 1;
        f.alloc_bytes += len;
    }
}

/// Record a new instance of `class_name`.
pub inline fn noteObject(class_name: []const u8) void {
    if (!@atomicLoad(bool, &enabled, .monotonic)) return;
    noteObjectSlow(class_name);
}

fn noteObjectSlow(class_name: []const u8) void {
    const s = active() orelse return;
    const entry = s.objects.getOrPut(backing, class_name) catch return;
    if (!entry.found_existing) {
        entry.key_ptr.* = backing.dupe(u8, class_name) catch {
            s.objects.swapRemoveAt(entry.index);
            return;
        };
        entry.value_ptr.* = 0;
    }
    entry.value_ptr.* += 1;
}

/// An allocator that reports every allocation to `noteAlloc`, for runtimes
/// that don't allocate from the collecting heap (which reports its own).
pub const TrackingAllocator = struct {
    child: std.mem.Allocator,

    pub fn allocator(self: *TrackingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(context));
        const result = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        noteAlloc(len);
        return result;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) noteAlloc(new_len - memory.len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(context));
        const result = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) noteAlloc(new_len - memory.len);
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

//------------------------------------------------------------------------------
// Report
//------------------------------------------------------------------------------

pub const ReportOptions = struct {
    /// Rows per table.
    limit: usize = 20,
};

/// `functions` indices, sorted by `lessThan`.
fn sortedFunctions(s: *const State, comptime lessThan: fn (void, FunctionStats, FunctionStats) bool) error{OutOfMemory}![]FunctionStats {
    const list = try backing.dupe(FunctionStats, s.functions.items);
    std.mem.sort(FunctionStats, list, {}, lessThan);
    return list;
}

fn bySelfTime(_: void, a: FunctionStats, b: FunctionStats) bool {
    if (a.self_ns != b.self_ns) return a.self_ns > b.self_ns;
    return std.mem.lessThan(u8, a.label, b.label);
}

fn byAllocBytes(_: void, a: FunctionStats, b: FunctionStats) bool {
    if (a.alloc_bytes != b.alloc_bytes) return a.alloc_bytes > b.alloc_bytes;
    return std.mem.lessThan(u8, a.label, b.label);
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn percent(part: u64, whole: u64) f64 {
    if (whole == 0) return 0;
    return 100.0 * @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(whole));
}

fn writeBytes(w: *std.Io.Writer, bytes: u64) std.Io.Writer.Error!void {
    const b: f64 = @floatFromInt(bytes);
    if (bytes < 1024) return w.print("{d} B", .{bytes});
    if (bytes < 1024 * 1024) return w.print("{d:.1} KiB", .{b / 1024});
    return w.print("{d:.1} MiB", .{b / (1024 * 1024)});
}

/// The human-readable report: the hottest functions by self time, the
/// biggest allocators, and the object allocation histogram.
pub fn writeReport(w: *std.Io.Writer, options: ReportOptions) (std.Io.Writer.Error || error{OutOfMemory})!void {
    const s = state orelse {
        try w.writeAll("No profile data: call Profile.start first.\n");
        return;
    };
    const elapsed = s.elapsedNs();
    try w.print("Fola profile: {d:.2} ms, {d} samples ({d:.3} ms interval){s}\n", .{
        ms(elapsed), s.samples, ms(s.interval_ns), if (s.running) " [still running]" else "",
    });

    // CPU: exact timings, with the sampled share alongside.
    const cpu = try sortedFunctions(s, bySelfTime);
    defer backing.free(cpu);
    try w.writeAll("\nCPU (by self time)\n");
    try w.print("  {s:>7} {s:>10} {s:>10} {s:>9} {s:>8}  {s}\n", .{ "%self", "self ms", "total ms", "calls", "samples", "function" });
    for (cpu[0..@min(cpu.len, options.limit)]) |f| {
        try w.print("  {d:>6.1}% {d:>10.3} {d:>10.3} {d:>9} {d:>8}  {s}\n", .{
            percent(f.self_ns, elapsed), ms(f.self_ns), ms(f.total_ns), f.calls, f.self_samples, f.label,
        });
    }
    if (cpu.len > options.limit) try w.print("  ... {d} more\n", .{cpu.len - options.limit});

    if (s.samples > 0) {
        // Hotspots: where samples landed, most first.
        try w.writeAll("\nHotspots (by samples on top of the stack)\n");
        var shown: usize = 0;
        const by_samples = try backing.dupe(FunctionStats, s.functions.items);
        defer backing.free(by_samples);
        std.mem.sort(FunctionStats, by_samples, {}, struct {
            fn lessThan(_: void, a: FunctionStats, b: FunctionStats) bool {
                if (a.self_samples != b.self_samples) return a.self_samples > b.self_samples;
                return std.mem.lessThan(u8, a.label, b.label);
            }
        }.lessThan);
        for (by_samples) |f| {
            if (f.self_samples == 0 or shown == options.limit) break;
            shown += 1;
            try w.print("  {d:>6.1}% {d:>8}  {s} ({d:.1}% on stack)\n", .{
                percent(f.self_samples, s.samples), f.self_samples, f.label, percent(f.total_samples, s.samples),
            });
        }
    }

    // Memory.
    try w.writeAll("\nAllocations: ");
    try w.print("{d} (", .{s.alloc_count});
    try writeBytes(w, s.alloc_bytes);
    try w.writeAll(")\n");
    if (s.alloc_count > 0) {
        const mem = try sortedFunctions(s, byAllocBytes);
        defer backing.free(mem);
        try w.print("  {s:>7} {s:>12} {s:>9}  {s}\n", .{ "%bytes", "bytes", "allocs", "function" });
        var shown: usize = 0;
        for (mem) |f| {
            if (f.alloc_count == 0 or shown == options.limit) break;
            shown += 1;
            try w.print("  {d:>6.1}% {d:>12} {d:>9}  {s}\n", .{ percent(f.alloc_bytes, s.alloc_bytes), f.alloc_bytes, f.alloc_count, f.label });
        }
    }

    try w.writeAll("\nObjects allocated (by class)\n");
    if (s.objects.count() == 0) {
        try w.writeAll("  (none)\n");
    } else {
        const Row = struct { name: []const u8, count: u64 };
        const rows = try backing.alloc(Row, s.objects.count());
        defer backing.free(rows);
        for (s.objects.keys(), s.objects.values(), 0..) |k, v, i| rows[i] = .{ .name = k, .count = v };
        std.mem.sort(Row, rows, {}, struct {
            fn lessThan(_: void, a: Row, b: Row) bool {
                if (a.count != b.count) return a.count > b.count;
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
        for (rows[0..@min(rows.len, options.limit)]) |row| try w.print("  {d:>9}  {s}\n", .{ row.count, row.name });
        if (rows.len > options.limit) try w.print("  ... {d} more\n", .{rows.len - options.limit});
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

const TestLabel = struct {
    text: []const u8,
    fn label(self: TestLabel, w: *std.Io.Writer) !void {
        try w.writeAll(self.text);
    }
};

fn useTestingAllocator() void {
    reset();
    backing = testing.allocator;
}

fn restoreAllocator() void {
    reset();
    backing = default_backing;
}

test "profiler: hooks do nothing until started" {
    useTestingAllocator();
    defer restoreAllocator();
    try testing.expect(enter(1, TestLabel{ .text = "a" }) == null);
    tick();
    noteAlloc(16);
    noteObject("Point");
    try testing.expect(results() == null);
    try testing.expect(!stop());
}

test "profiler: counts calls and nests self/total time" {
    useTestingAllocator();
    defer restoreAllocator();
    try start(.{});
    const outer = enter(1, TestLabel{ .text = "Object#outer" });
    const inner = enter(2, TestLabel{ .text = "Object#inner" });
    exit(inner);
    const inner2 = enter(2, TestLabel{ .text = "unused: the key is known" });
    exit(inner2);
    exit(outer);
    try testing.expect(stop());

    const s = results().?;
    try testing.expectEqual(@as(usize, 3), s.functions.items.len);
    const main = s.functions.items[0];
    const o = s.functions.items[1];
    const i = s.functions.items[2];
    try testing.expectEqualStrings(root_label, main.label);
    try testing.expectEqualStrings("Object#outer", o.label);
    try testing.expectEqualStrings("Object#inner", i.label);
    try testing.expectEqual(@as(u64, 1), o.calls);
    try testing.expectEqual(@as(u64, 2), i.calls);
    try testing.expect(o.total_ns >= i.total_ns);
    try testing.expectEqual(o.total_ns, o.self_ns + i.total_ns);
    try testing.expectEqual(@as(usize, 0), s.stack.items.len);
}

test "profiler: recursion counts total time once" {
    useTestingAllocator();
    defer restoreAllocator();
    try start(.{});
    const a = enter(1, TestLabel{ .text = "Object#fib" });
    const b = enter(1, TestLabel{ .text = "Object#fib" });
    const c = enter(1, TestLabel{ .text = "Object#fib" });
    exit(c);
    exit(b);
    exit(a);
    _ = stop();
    const fib = results().?.functions.items[1];
    try testing.expectEqual(@as(u64, 3), fib.calls);
    // Every nanosecond spent in fib is self time, counted once.
    try testing.expectEqual(fib.total_ns, fib.self_ns);
}

test "profiler: samples record collapsed stacks" {
    useTestingAllocator();
    defer restoreAllocator();
    try start(.{ .interval_ns = 1 });
    const a = enter(1, TestLabel{ .text = "Object#a" });
    const b = enter(2, TestLabel{ .text = "Object#b" });
    for (0..check_every * 3) |_| tick();
    exit(b);
    exit(a);
    _ = stop();
    const s = results().?;
    try testing.expect(s.samples >= 1);
    try testing.expectEqual(s.samples, s.stacks.get("<main>;Object#a;Object#b").?);
    try testing.expectEqual(s.samples, s.functions.items[2].self_samples);
    try testing.expectEqual(s.samples, s.functions.items[1].total_samples);
    try testing.expectEqual(@as(u64, 0), s.functions.items[1].self_samples);
}

test "profiler: attributes allocations and counts objects" {
    useTestingAllocator();
    defer restoreAllocator();
    try start(.{});
    noteAlloc(8);
    const a = enter(1, TestLabel{ .text = "Point.build" });
    noteAlloc(32);
    noteAlloc(32);
    noteObject("Point");
    noteObject("Point");
    noteObject("Array");
    exit(a);
    _ = stop();
    noteAlloc(1000); // after stop: ignored
    const s = results().?;
    try testing.expectEqual(@as(u64, 3), s.alloc_count);
    try testing.expectEqual(@as(u64, 72), s.alloc_bytes);
    try testing.expectEqual(@as(u64, 64), s.functions.items[1].alloc_bytes);
    try testing.expectEqual(@as(u64, 2), s.objects.get("Point").?);
    try testing.expectEqual(@as(u64, 1), s.objects.get("Array").?);
}

test "profiler: stop closes open frames and ignores their late exits" {
    useTestingAllocator();
    defer restoreAllocator();
    try start(.{});
    const a = enter(1, TestLabel{ .text = "Object#a" });
    _ = stop();
    exit(a);
    try testing.expectEqual(@as(u64, 1), results().?.functions.items[1].calls);
    try testing.expectError(error.AlreadyRunning, blk: {
        try start(.{});
        break :blk start(.{});
    });
    // A frame entered before this profile started is never popped by it.
    exit(a);
    try testing.expectEqual(@as(usize, 1), results().?.stack.items.len);
}

test "profiler: TrackingAllocator reports allocations" {
    useTestingAllocator();
    defer restoreAllocator();
    var tracking: TrackingAllocator = .{ .child = testing.allocator };
    const a = tracking.allocator();
    try start(.{});
    const bytes = try a.alloc(u8, 100);
    a.free(bytes);
    _ = stop();
    try testing.expectEqual(@as(u64, 1), results().?.alloc_count);
    try testing.expectEqual(@as(u64, 100), results().?.alloc_bytes);
}

test "profiler: report lists hottest functions, allocations and objects" {
    useTestingAllocator();
    defer restoreAllocator();
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeReport(&w, .{});
    try testing.expectEqualStrings("No profile data: call Profile.start first.\n", w.buffered());

    try start(.{});
    const a = enter(1, TestLabel{ .text = "Object#busy" });
    noteAlloc(40);
    noteObject("Point");
    exit(a);
    _ = stop();
    w = .fixed(&buf);
    try writeReport(&w, .{});
    const text = w.buffered();
    try testing.expect(std.mem.startsWith(u8, text, "Fola profile: "));
    try testing.expect(std.mem.indexOf(u8, text, "CPU (by self time)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Object#busy") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Allocations: 1 (40 B)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "        1  Point") != null);
}
