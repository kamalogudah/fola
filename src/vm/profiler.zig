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
//! - **Objects.** `noteObject` counts instances created, and their bytes,
//!   by type (class name), and which function created them: allocation
//!   tracking by type.
//!
//! From these, the report side finds *hotspots* (functions with the biggest
//! share of self time), writes the collapsed stacks a flame graph is drawn
//! from (`writeCollapsed`), and renders the whole profile as text or as a
//! self-contained HTML page with an SVG flame graph (`writeReport`).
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

/// Why a profile couldn't start: out of memory, or one is already running.
pub const Error = error{ OutOfMemory, AlreadyRunning };

/// Time, calls and allocations attributed to one function.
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

/// Instances of one type created while profiling.
pub const TypeStats = struct {
    count: u64 = 0,
    /// The instances' own (shallow) size: not the elements, ivars or
    /// strings they go on to hold, which count as allocations of the
    /// function that adds them.
    bytes: u64 = 0,
};

/// A (type, allocating function) pair, counted for the allocation report.
pub const TypeSite = struct {
    /// `State.types` index.
    type_index: u32,
    /// `State.functions` index.
    function: u32,
};

const Frame = struct {
    function: u32,
    start_ns: u64,
    child_ns: u64 = 0,
};

/// Everything one profile records: the sampled stacks, per-function and
/// per-type statistics, and the current call stack.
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
    /// Type (class name) -> instances created and their bytes.
    types: std.StringArrayHashMapUnmanaged(TypeStats) = .empty,
    /// (type, function) -> instances of the type that function created.
    type_sites: std.AutoHashMapUnmanaged(TypeSite, u64) = .empty,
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
        for (self.types.keys()) |k| a.free(k);
        self.types.deinit(a);
        self.type_sites.deinit(a);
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
            const at = self.key_buffer.items.len;
            self.key_buffer.appendSlice(backing, f.label) catch return;
            // `;` separates frames in the collapsed format.
            std.mem.replaceScalar(u8, self.key_buffer.items[at..], ';', ',');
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

/// How `start` configures a profile.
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

/// Whether a profile is in progress.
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

/// Record a new instance of `type_name` (a class name), `bytes` in size,
/// created by the function on top of the stack.
pub inline fn noteObject(type_name: []const u8, bytes: usize) void {
    if (!@atomicLoad(bool, &enabled, .monotonic)) return;
    noteObjectSlow(type_name, bytes);
}

fn noteObjectSlow(type_name: []const u8, bytes: usize) void {
    const s = active() orelse return;
    const entry = s.types.getOrPut(backing, type_name) catch return;
    if (!entry.found_existing) {
        entry.key_ptr.* = backing.dupe(u8, type_name) catch {
            // The new entry is the last, so removing it moves no other.
            s.types.swapRemoveAt(entry.index);
            return;
        };
        entry.value_ptr.* = .{};
    }
    entry.value_ptr.count += 1;
    entry.value_ptr.bytes += bytes;
    if (s.stack.items.len == 0) return;
    const site = s.type_sites.getOrPut(backing, .{
        .type_index = @intCast(entry.index),
        .function = s.stack.items[s.stack.items.len - 1].function,
    }) catch return;
    if (!site.found_existing) site.value_ptr.* = 0;
    site.value_ptr.* += 1;
}

/// An allocator that reports every allocation to `noteAlloc`, for runtimes
/// that don't allocate from the collecting heap (which reports its own).
pub const TrackingAllocator = struct {
    child: std.mem.Allocator,

    /// The wrapping allocator; forwards to `child` and records each allocation.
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
// Analysis
//------------------------------------------------------------------------------

/// A function that takes a large share of the profile's time in its own code.
pub const Hotspot = struct {
    label: []const u8,
    calls: u64,
    self_ns: u64,
    total_ns: u64,
    self_samples: u64,
    total_samples: u64,
    /// `self_ns` as a fraction (0..1) of the profile's elapsed time.
    self_share: f64,
};

/// Which functions `hotspots` reports.
pub const HotspotOptions = struct {
    /// At most this many hotspots, hottest first.
    limit: usize = 10,
    /// The smallest share (0..1) of the elapsed time a function must spend
    /// in its own code to count as a hotspot.
    threshold: f64 = 0.05,
};

/// The functions spending at least `options.threshold` of the profile's time
/// in their own code, hottest first. Self time is measured exactly (not
/// sampled), so hotspots are found however short the profile. The caller
/// frees the slice with `allocator`; labels point into `s`.
pub fn hotspots(s: *const State, allocator: std.mem.Allocator, options: HotspotOptions) error{OutOfMemory}![]Hotspot {
    const elapsed = s.elapsedNs();
    var list: std.ArrayList(Hotspot) = .empty;
    errdefer list.deinit(allocator);
    for (s.functions.items) |f| {
        const share = fraction(f.self_ns, elapsed);
        if (f.self_ns == 0 or share < options.threshold) continue;
        try list.append(allocator, .{
            .label = f.label,
            .calls = f.calls,
            .self_ns = f.self_ns,
            .total_ns = f.total_ns,
            .self_samples = f.self_samples,
            .total_samples = f.total_samples,
            .self_share = share,
        });
    }
    std.mem.sort(Hotspot, list.items, {}, struct {
        fn lessThan(_: void, a: Hotspot, b: Hotspot) bool {
            if (a.self_ns != b.self_ns) return a.self_ns > b.self_ns;
            return std.mem.lessThan(u8, a.label, b.label);
        }
    }.lessThan);
    list.shrinkRetainingCapacity(@min(list.items.len, options.limit));
    return list.toOwnedSlice(allocator);
}

/// A collapsed stack and how many samples saw it.
pub const StackCount = struct {
    stack: []const u8,
    count: u64,
};

fn byCountDesc(_: void, a: StackCount, b: StackCount) bool {
    if (a.count != b.count) return a.count > b.count;
    return std.mem.lessThan(u8, a.stack, b.stack);
}

fn byStack(_: void, a: StackCount, b: StackCount) bool {
    return std.mem.lessThan(u8, a.stack, b.stack);
}

/// Every sampled stack, sorted by `lessThan`. Freed with `backing`.
fn sortedStacks(s: *const State, comptime lessThan: fn (void, StackCount, StackCount) bool) error{OutOfMemory}![]StackCount {
    const rows = try backing.alloc(StackCount, s.stacks.count());
    for (s.stacks.keys(), s.stacks.values(), rows) |k, v, *row| row.* = .{ .stack = k, .count = v };
    std.mem.sort(StackCount, rows, {}, lessThan);
    return rows;
}

/// The sampled stacks in the collapsed ("folded") format flame graph tools
/// read (`flamegraph.pl`, speedscope, inferno): one line per distinct stack,
/// frames root first and joined with `;`, then a space and the sample count.
pub fn writeCollapsed(s: *const State, w: *std.Io.Writer) (std.Io.Writer.Error || error{OutOfMemory})!void {
    const rows = try sortedStacks(s, byStack);
    defer backing.free(rows);
    for (rows) |row| try w.print("{s} {d}\n", .{ row.stack, row.count });
}

/// One type's allocations, with the function that created most of them.
pub const TypeRow = struct {
    name: []const u8,
    count: u64,
    bytes: u64,
    /// The label of the function that created the most instances, and how
    /// many it created; null when none were created inside the profile's
    /// frames.
    top_function: ?[]const u8 = null,
    top_count: u64 = 0,
};

/// Allocations by type, most instances first. Freed with `backing`.
fn typeRows(s: *const State) error{OutOfMemory}![]TypeRow {
    const rows = try backing.alloc(TypeRow, s.types.count());
    for (s.types.keys(), s.types.values(), rows) |k, v, *row| row.* = .{ .name = k, .count = v.count, .bytes = v.bytes };
    var it = s.type_sites.iterator();
    while (it.next()) |entry| {
        const row = &rows[entry.key_ptr.type_index];
        const label = s.functions.items[entry.key_ptr.function].label;
        const count = entry.value_ptr.*;
        const better = count > row.top_count or
            (count == row.top_count and row.top_function != null and std.mem.lessThan(u8, label, row.top_function.?));
        if (better) {
            row.top_function = label;
            row.top_count = count;
        }
    }
    std.mem.sort(TypeRow, rows, {}, struct {
        fn lessThan(_: void, a: TypeRow, b: TypeRow) bool {
            if (a.count != b.count) return a.count > b.count;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return rows;
}

/// The call tree the sampled stacks form: what a flame graph draws. Each
/// node is a frame reached by one path from the root, `value` samples wide.
pub const FlameGraph = struct {
    nodes: std.ArrayList(Node) = .empty,
    /// Samples in all stacks: the root's width.
    total: u64 = 0,
    /// The deepest node's depth (the root, `<main>`, is depth 0).
    max_depth: u32 = 0,

    /// The null node index.
    pub const none = std.math.maxInt(u32);

    /// One frame of the call tree; children are a linked list in first-seen order.
    pub const Node = struct {
        label: []const u8,
        value: u64 = 0,
        depth: u32,
        first_child: u32 = none,
        last_child: u32 = none,
        next_sibling: u32 = none,
    };

    /// Build the tree from `s`'s stacks. Labels point into `s`.
    pub fn build(s: *const State, allocator: std.mem.Allocator) error{OutOfMemory}!FlameGraph {
        var graph: FlameGraph = .{};
        errdefer graph.deinit(allocator);
        // Inserting stacks in sorted order leaves children sorted by label,
        // as flame graphs are drawn.
        const rows = try sortedStacks(s, byStack);
        defer backing.free(rows);
        // A virtual root above every stack's first frame.
        try graph.nodes.append(allocator, .{ .label = "", .depth = 0 });
        for (rows) |row| {
            graph.total += row.count;
            graph.nodes.items[0].value += row.count;
            var parent: u32 = 0;
            var depth: u32 = 0;
            var frames = std.mem.splitScalar(u8, row.stack, ';');
            while (frames.next()) |label| : (depth += 1) {
                parent = try graph.child(allocator, parent, label, depth);
                graph.nodes.items[parent].value += row.count;
            }
            graph.max_depth = @max(graph.max_depth, depth -| 1);
        }
        return graph;
    }

    /// Free the nodes.
    pub fn deinit(self: *FlameGraph, allocator: std.mem.Allocator) void {
        self.nodes.deinit(allocator);
    }

    /// `parent`'s child labelled `label`, added if missing.
    fn child(self: *FlameGraph, allocator: std.mem.Allocator, parent: u32, label: []const u8, depth: u32) error{OutOfMemory}!u32 {
        // Stacks arrive sorted, so a matching child is the last one added.
        const last = self.nodes.items[parent].last_child;
        if (last != none and std.mem.eql(u8, self.nodes.items[last].label, label)) return last;
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(allocator, .{ .label = label, .depth = depth });
        const p = &self.nodes.items[parent];
        if (last == none) p.first_child = index else self.nodes.items[last].next_sibling = index;
        p.last_child = index;
        return index;
    }

    /// The real roots (children of the virtual root).
    pub fn roots(self: *const FlameGraph) u32 {
        return self.nodes.items[0].first_child;
    }
};

//------------------------------------------------------------------------------
// Report
//------------------------------------------------------------------------------

/// The report formats `writeReport` can produce.
pub const Format = enum {
    /// The plain-text report (`writeTextReport`).
    text,
    /// A self-contained HTML page with an SVG flame graph (`writeHtmlReport`).
    html,
    /// Collapsed stacks, for external flame graph tools (`writeCollapsed`).
    collapsed,

    /// The format a report saved to `path` should have, by its extension:
    /// `.html`/`.htm`, `.folded`/`.collapsed`/`.stacks`, else text.
    pub fn fromPath(path: []const u8) Format {
        const ext = std.fs.path.extension(path);
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(ext, ".html") or eq(ext, ".htm")) return .html;
        if (eq(ext, ".folded") or eq(ext, ".collapsed") or eq(ext, ".stacks")) return .collapsed;
        return .text;
    }
};

/// How `writeReport` renders a profile.
pub const ReportOptions = struct {
    format: Format = .text,
    /// Rows per table.
    limit: usize = 20,
    /// See `HotspotOptions.threshold`.
    hotspot_threshold: f64 = 0.05,
};

/// Why a report couldn't be written.
pub const ReportError = std.Io.Writer.Error || error{OutOfMemory};

/// `functions` copied and sorted by `lessThan`. Freed with `backing`.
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

fn fraction(part: u64, whole: u64) f64 {
    if (whole == 0) return 0;
    return @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(whole));
}

fn percent(part: u64, whole: u64) f64 {
    return 100.0 * fraction(part, whole);
}

fn writeBytes(w: *std.Io.Writer, bytes: u64) std.Io.Writer.Error!void {
    const b: f64 = @floatFromInt(bytes);
    if (bytes < 1024) return w.print("{d} B", .{bytes});
    if (bytes < 1024 * 1024) return w.print("{d:.1} KiB", .{b / 1024});
    return w.print("{d:.1} MiB", .{b / (1024 * 1024)});
}

const no_data = "No profile data: call Profile.start first.\n";

/// The report on the current (or last) profile, in `options.format`.
pub fn writeReport(w: *std.Io.Writer, options: ReportOptions) ReportError!void {
    switch (options.format) {
        .text => return writeTextReport(w, options),
        .html => return writeHtmlReport(w, options),
        .collapsed => if (state) |s| return writeCollapsed(s, w),
    }
}

/// The human-readable report: the hottest functions by self time, the
/// hotspots and hottest stacks, the biggest allocators, and allocations by
/// type.
pub fn writeTextReport(w: *std.Io.Writer, options: ReportOptions) ReportError!void {
    const s = state orelse return w.writeAll(no_data);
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

    const hot = try hotspots(s, backing, .{ .limit = options.limit, .threshold = options.hotspot_threshold });
    defer backing.free(hot);
    try w.print("\nHotspots (>= {d:.1}% of the time in their own code)\n", .{100 * options.hotspot_threshold});
    if (hot.len == 0) try w.writeAll("  (none)\n");
    for (hot, 1..) |h, rank| {
        try w.print("  {d:>2}. {s}: {d:.1}% self ({d:.3} ms in {d} calls)", .{ rank, h.label, 100 * h.self_share, ms(h.self_ns), h.calls });
        if (s.samples > 0) try w.print(", on top in {d:.1}% of samples", .{percent(h.self_samples, s.samples)});
        try w.writeAll("\n");
    }

    if (s.samples > 0) {
        const stacks = try sortedStacks(s, byCountDesc);
        defer backing.free(stacks);
        const shown = @min(stacks.len, options.limit, 5);
        try w.writeAll("\nHottest stacks (by samples)\n");
        for (stacks[0..shown]) |row| try w.print("  {d:>6.1}% {d:>8}  {s}\n", .{ percent(row.count, s.samples), row.count, row.stack });
        if (stacks.len > shown) try w.print("  ... {d} more (Profile.flamegraph has them all)\n", .{stacks.len - shown});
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

    try w.writeAll("\nObjects allocated (by type)\n");
    if (s.types.count() == 0) {
        try w.writeAll("  (none)\n");
    } else {
        const rows = try typeRows(s);
        defer backing.free(rows);
        try w.print("  {s:>9} {s:>12}  {s}\n", .{ "count", "bytes", "type (created most by)" });
        for (rows[0..@min(rows.len, options.limit)]) |row| {
            try w.print("  {d:>9} {d:>12}  {s}", .{ row.count, row.bytes, row.name });
            if (row.top_function) |f| try w.print(" ({s}: {d})", .{ f, row.top_count });
            try w.writeAll("\n");
        }
        if (rows.len > options.limit) try w.print("  ... {d} more\n", .{rows.len - options.limit});
    }
}

/// `text` with HTML's special characters escaped.
fn writeEscaped(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var done: usize = 0;
    for (text, 0..) |c, i| {
        const entity: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        try w.writeAll(text[done..i]);
        try w.writeAll(entity);
        done = i + 1;
    }
    try w.writeAll(text[done..]);
}

const html_head =
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Fola profile</title>
    \\<style>
    \\:root { --bg: #fbfaf8; --fg: #1f1d1a; --muted: #6b665e; --line: #e4e0d8; --card: #ffffff; --bar: #d9622b; color-scheme: light dark; }
    \\@media (prefers-color-scheme: dark) { :root { --bg: #161513; --fg: #ece9e3; --muted: #a39d93; --line: #34312c; --card: #1f1d1a; --bar: #f08a4b; } }
    \\* { box-sizing: border-box; }
    \\body { margin: 0; background: var(--bg); color: var(--fg); font: 14px/1.5 system-ui, -apple-system, "Segoe UI", sans-serif; }
    \\main { max-width: 1240px; margin: 0 auto; padding: 24px 16px 48px; }
    \\h1 { font-size: 22px; margin: 0 0 4px; }
    \\h2 { font-size: 16px; margin: 32px 0 8px; }
    \\p.note, .muted { color: var(--muted); }
    \\.summary { display: flex; flex-wrap: wrap; gap: 8px 24px; margin: 8px 0 0; color: var(--muted); }
    \\.summary b { color: var(--fg); font-variant-numeric: tabular-nums; }
    \\.scroll { overflow-x: auto; }
    \\table { border-collapse: collapse; width: 100%; background: var(--card); }
    \\th, td { padding: 4px 10px; border-bottom: 1px solid var(--line); text-align: right; white-space: nowrap; font-variant-numeric: tabular-nums; }
    \\th { font-weight: 600; color: var(--muted); }
    \\td.name, th.name { text-align: left; white-space: normal; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 13px; word-break: break-all; }
    \\th.name { font-family: inherit; font-size: 14px; }
    \\.share { position: relative; min-width: 90px; }
    \\.share span { position: absolute; left: 0; top: 4px; bottom: 4px; background: var(--bar); opacity: .25; border-radius: 2px; }
    \\ol.hot { padding-left: 24px; }
    \\ol.hot code, td code { font-size: 13px; }
    \\svg.flame { width: 100%; height: auto; display: block; background: var(--card); border: 1px solid var(--line); }
    \\svg.flame text { font: 11px ui-monospace, SFMono-Regular, Menlo, monospace; fill: #1f1d1a; pointer-events: none; }
    \\svg.flame g:hover rect { stroke: var(--fg); stroke-width: 1; }
    \\</style>
    \\</head>
    \\<body>
    \\<main>
    \\
;

/// A share of the total as a cell with a proportional bar behind it.
fn writeShareCell(w: *std.Io.Writer, part: u64, whole: u64) std.Io.Writer.Error!void {
    const p = percent(part, whole);
    try w.print("<td class=\"share\"><span style=\"width:{d:.1}%\"></span>{d:.1}%</td>", .{ @min(p, 100), p });
}

/// The report as a self-contained HTML page: a summary, the hotspots, an SVG
/// flame graph of the samples, and the CPU, allocation and type tables.
pub fn writeHtmlReport(w: *std.Io.Writer, options: ReportOptions) ReportError!void {
    try w.writeAll(html_head);
    const s = state orelse {
        try w.writeAll("<h1>Fola profile</h1>\n<p class=\"note\">No profile data: call <code>Profile.start</code> first.</p>\n</main>\n</body>\n</html>\n");
        return;
    };
    const elapsed = s.elapsedNs();
    try w.writeAll("<h1>Fola profile</h1>\n<div class=\"summary\">");
    try w.print("<span><b>{d:.2} ms</b> elapsed</span>", .{ms(elapsed)});
    try w.print("<span><b>{d}</b> samples every {d:.3} ms</span>", .{ s.samples, ms(s.interval_ns) });
    try w.print("<span><b>{d}</b> functions</span>", .{s.functions.items.len});
    try w.print("<span><b>{d}</b> allocations (", .{s.alloc_count});
    try writeBytes(w, s.alloc_bytes);
    try w.writeAll(")</span>");
    if (s.running) try w.writeAll("<span><b>still running</b></span>");
    try w.writeAll("</div>\n");

    // Hotspots.
    const hot = try hotspots(s, backing, .{ .limit = options.limit, .threshold = options.hotspot_threshold });
    defer backing.free(hot);
    try w.print("<h2>Hotspots</h2>\n<p class=\"note\">Functions spending at least {d:.1}% of the time in their own code.</p>\n", .{100 * options.hotspot_threshold});
    if (hot.len == 0) {
        try w.writeAll("<p class=\"muted\">None.</p>\n");
    } else {
        try w.writeAll("<ol class=\"hot\">\n");
        for (hot) |h| {
            try w.writeAll("<li><code>");
            try writeEscaped(w, h.label);
            try w.print("</code>: <b>{d:.1}%</b> self, {d:.3} ms in {d} calls", .{ 100 * h.self_share, ms(h.self_ns), h.calls });
            if (s.samples > 0) try w.print(", on top in {d:.1}% of samples", .{percent(h.self_samples, s.samples)});
            try w.writeAll("</li>\n");
        }
        try w.writeAll("</ol>\n");
    }

    // Flame graph.
    try w.writeAll("<h2>Flame graph</h2>\n");
    try writeFlameGraphSvg(s, w);

    // CPU.
    const cpu = try sortedFunctions(s, bySelfTime);
    defer backing.free(cpu);
    try w.writeAll("<h2>CPU (by self time)</h2>\n<div class=\"scroll\"><table>\n<tr><th>% self</th><th>self ms</th><th>total ms</th><th>calls</th><th>samples</th><th class=\"name\">function</th></tr>\n");
    for (cpu[0..@min(cpu.len, options.limit)]) |f| {
        try w.writeAll("<tr>");
        try writeShareCell(w, f.self_ns, elapsed);
        try w.print("<td>{d:.3}</td><td>{d:.3}</td><td>{d}</td><td>{d}</td><td class=\"name\">", .{ ms(f.self_ns), ms(f.total_ns), f.calls, f.self_samples });
        try writeEscaped(w, f.label);
        try w.writeAll("</td></tr>\n");
    }
    try w.writeAll("</table></div>\n");
    if (cpu.len > options.limit) try w.print("<p class=\"muted\">... {d} more</p>\n", .{cpu.len - options.limit});

    // Memory by function.
    try w.writeAll("<h2>Allocations (by function)</h2>\n");
    if (s.alloc_count == 0) {
        try w.writeAll("<p class=\"muted\">None.</p>\n");
    } else {
        const mem = try sortedFunctions(s, byAllocBytes);
        defer backing.free(mem);
        try w.writeAll("<div class=\"scroll\"><table>\n<tr><th>% bytes</th><th>bytes</th><th>allocations</th><th class=\"name\">function</th></tr>\n");
        var shown: usize = 0;
        for (mem) |f| {
            if (f.alloc_count == 0 or shown == options.limit) break;
            shown += 1;
            try w.writeAll("<tr>");
            try writeShareCell(w, f.alloc_bytes, s.alloc_bytes);
            try w.print("<td>{d}</td><td>{d}</td><td class=\"name\">", .{ f.alloc_bytes, f.alloc_count });
            try writeEscaped(w, f.label);
            try w.writeAll("</td></tr>\n");
        }
        try w.writeAll("</table></div>\n");
    }

    // Memory by type.
    try w.writeAll("<h2>Objects allocated (by type)</h2>\n");
    if (s.types.count() == 0) {
        try w.writeAll("<p class=\"muted\">None.</p>\n");
    } else {
        const rows = try typeRows(s);
        defer backing.free(rows);
        var total: u64 = 0;
        for (rows) |row| total += row.count;
        try w.writeAll("<div class=\"scroll\"><table>\n<tr><th>% objects</th><th>count</th><th>bytes</th><th class=\"name\">type</th><th class=\"name\">created most by</th></tr>\n");
        for (rows[0..@min(rows.len, options.limit)]) |row| {
            try w.writeAll("<tr>");
            try writeShareCell(w, row.count, total);
            try w.print("<td>{d}</td><td>{d}</td><td class=\"name\">", .{ row.count, row.bytes });
            try writeEscaped(w, row.name);
            try w.writeAll("</td><td class=\"name\">");
            if (row.top_function) |f| {
                try writeEscaped(w, f);
                try w.print(" ({d})", .{row.top_count});
            }
            try w.writeAll("</td></tr>\n");
        }
        try w.writeAll("</table></div>\n");
        if (rows.len > options.limit) try w.print("<p class=\"muted\">... {d} more</p>\n", .{rows.len - options.limit});
    }
    try w.writeAll("<p class=\"note\">Generated by Fola's built-in profiler (<code>require 'profile'</code>).</p>\n</main>\n</body>\n</html>\n");
}

const flame_width: f64 = 1200;
const flame_row: u32 = 17;

/// A warm, stable color for a frame: the same label always gets the same.
fn flameColor(label: []const u8) struct { h: u32, s: u32, l: u32 } {
    if (std.mem.eql(u8, label, root_label)) return .{ .h = 30, .s = 10, .l = 70 };
    const hash = std.hash.Wyhash.hash(0, label);
    return .{ .h = @intCast(hash % 50), .s = @intCast(65 + (hash >> 8) % 25), .l = @intCast(58 + (hash >> 16) % 12) };
}

/// The sampled stacks drawn as an SVG flame graph: the root at the bottom,
/// callees stacked above their callers, each frame as wide as its share of
/// the samples. Hovering a frame shows its full name and share.
pub fn writeFlameGraphSvg(s: *const State, w: *std.Io.Writer) ReportError!void {
    if (s.samples == 0) {
        try w.writeAll("<p class=\"muted\">No samples were taken: the profile was shorter than the sampling interval. Profile with a smaller <code>interval:</code>.</p>\n");
        return;
    }
    var graph = try FlameGraph.build(s, backing);
    defer graph.deinit(backing);
    const rows = graph.max_depth + 1;
    const height = rows * flame_row;
    try w.print("<svg class=\"flame\" viewBox=\"0 0 {d} {d}\" role=\"img\" aria-label=\"Flame graph\">\n", .{ flame_width, height });

    // Depth-first, with an explicit stack: recursion can be deep.
    const Item = struct { node: u32, x: f64 };
    var pending: std.ArrayList(Item) = .empty;
    defer pending.deinit(backing);
    var x: f64 = 0;
    var root = graph.roots();
    const scale = flame_width / @as(f64, @floatFromInt(graph.total));
    while (root != FlameGraph.none) : (root = graph.nodes.items[root].next_sibling) {
        try pending.append(backing, .{ .node = root, .x = x });
        x += @as(f64, @floatFromInt(graph.nodes.items[root].value)) * scale;
    }
    while (pending.pop()) |item| {
        const node = graph.nodes.items[item.node];
        const width = @as(f64, @floatFromInt(node.value)) * scale;
        // Frames narrower than this are invisible (and so are their callees,
        // which are narrower still).
        if (width < 0.3) continue;
        const y = (graph.max_depth - node.depth) * flame_row;
        const color = flameColor(node.label);
        try w.writeAll("<g><title>");
        try writeEscaped(w, node.label);
        try w.print(" ({d} samples, {d:.2}%)</title>", .{ node.value, percent(node.value, graph.total) });
        try w.print("<rect x=\"{d:.2}\" y=\"{d}\" width=\"{d:.2}\" height=\"{d}\" rx=\"2\" fill=\"hsl({d},{d}%,{d}%)\"/>", .{
            item.x, y, @max(width - 0.5, 0.1), flame_row - 1, color.h, color.s, color.l,
        });
        // Label the frame with as much of its name as fits.
        const fits: usize = @intFromFloat(@max((width - 6) / 6.7, 0));
        if (fits >= 3) {
            try w.print("<text x=\"{d:.2}\" y=\"{d}\">", .{ item.x + 3, y + flame_row - 5 });
            if (node.label.len <= fits) {
                try writeEscaped(w, node.label);
            } else {
                var cut = fits - 2;
                // Don't split a UTF-8 sequence.
                while (cut > 0 and node.label[cut] & 0xC0 == 0x80) cut -= 1;
                try writeEscaped(w, node.label[0..cut]);
                try w.writeAll("..");
            }
            try w.writeAll("</text>");
        }
        try w.writeAll("</g>\n");
        var cx = item.x;
        var c = node.first_child;
        while (c != FlameGraph.none) : (c = graph.nodes.items[c].next_sibling) {
            try pending.append(backing, .{ .node = c, .x = cx });
            cx += @as(f64, @floatFromInt(graph.nodes.items[c].value)) * scale;
        }
    }
    try w.writeAll("</svg>\n<p class=\"note\">Each box is a function; its width is its share of the samples, and the functions it called sit on top of it. Hover a box for its full name.</p>\n");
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

/// Take a sample now, with whatever is on the stack.
fn forceSample() void {
    state.?.sample();
}

/// Pretend `ns` passed in the frame on top of the stack, so tests needn't
/// depend on the clock.
fn spend(ns: u64) void {
    const s = state.?;
    for (s.stack.items) |*frame| frame.start_ns -|= ns;
    s.start_ns -|= ns;
}

test "profiler: hooks do nothing until started" {
    useTestingAllocator();
    defer restoreAllocator();
    try testing.expect(enter(1, TestLabel{ .text = "a" }) == null);
    tick();
    noteAlloc(16);
    noteObject("Point", 32);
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

test "profiler: attributes allocations and tracks objects by type" {
    useTestingAllocator();
    defer restoreAllocator();
    try start(.{});
    noteAlloc(8);
    noteObject("Array", 24);
    const a = enter(1, TestLabel{ .text = "Point.build" });
    noteAlloc(32);
    noteAlloc(32);
    noteObject("Point", 100);
    noteObject("Point", 100);
    noteObject("Array", 24);
    exit(a);
    _ = stop();
    noteAlloc(1000); // after stop: ignored
    noteObject("Point", 100);
    const s = results().?;
    try testing.expectEqual(@as(u64, 3), s.alloc_count);
    try testing.expectEqual(@as(u64, 72), s.alloc_bytes);
    try testing.expectEqual(@as(u64, 64), s.functions.items[1].alloc_bytes);
    try testing.expectEqual(TypeStats{ .count = 2, .bytes = 200 }, s.types.get("Point").?);
    try testing.expectEqual(TypeStats{ .count = 2, .bytes = 48 }, s.types.get("Array").?);

    const rows = try typeRows(s);
    defer backing.free(rows);
    try testing.expectEqual(@as(usize, 2), rows.len);
    // Ties in count are broken by name.
    try testing.expectEqualStrings("Array", rows[0].name);
    // One Array each from <main> and Point.build: the tie goes to the
    // label sorting first.
    try testing.expectEqualStrings("<main>", rows[0].top_function.?);
    try testing.expectEqual(@as(u64, 1), rows[0].top_count);
    try testing.expectEqualStrings("Point", rows[1].name);
    try testing.expectEqualStrings("Point.build", rows[1].top_function.?);
    try testing.expectEqual(@as(u64, 2), rows[1].top_count);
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

test "profiler: hotspots are the functions over the threshold, hottest first" {
    useTestingAllocator();
    defer restoreAllocator();
    try start(.{});
    const hot = enter(1, TestLabel{ .text = "Object#hot" });
    spend(80 * std.time.ns_per_ms);
    exit(hot);
    const warm = enter(2, TestLabel{ .text = "Object#warm" });
    spend(15 * std.time.ns_per_ms);
    exit(warm);
    const cold = enter(3, TestLabel{ .text = "Object#cold" });
    exit(cold);
    _ = stop();
    const s = results().?;

    const found = try hotspots(s, testing.allocator, .{});
    defer testing.allocator.free(found);
    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqualStrings("Object#hot", found[0].label);
    try testing.expectEqualStrings("Object#warm", found[1].label);
    try testing.expect(found[0].self_share > 0.75 and found[0].self_share <= 1);
    try testing.expect(found[1].self_share > 0.10);
    try testing.expectEqual(@as(u64, 1), found[0].calls);

    const top = try hotspots(s, testing.allocator, .{ .limit = 1 });
    defer testing.allocator.free(top);
    try testing.expectEqual(@as(usize, 1), top.len);
    const strict = try hotspots(s, testing.allocator, .{ .threshold = 0.9 });
    defer testing.allocator.free(strict);
    try testing.expectEqual(@as(usize, 0), strict.len);
}

test "profiler: collapsed stacks are sorted and escape separators" {
    useTestingAllocator();
    defer restoreAllocator();
    try start(.{});
    const b = enter(2, TestLabel{ .text = "Object#b" });
    forceSample();
    forceSample();
    exit(b);
    const a = enter(1, TestLabel{ .text = "Object#a" });
    const odd = enter(3, TestLabel{ .text = "block (x;y.fola:1)" });
    forceSample();
    exit(odd);
    exit(a);
    forceSample();
    _ = stop();

    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeCollapsed(results().?, &w);
    try testing.expectEqualStrings(
        \\<main> 1
        \\<main>;Object#a;block (x,y.fola:1) 1
        \\<main>;Object#b 2
        \\
    , w.buffered());

    w = .fixed(&buf);
    try writeReport(&w, .{ .format = .collapsed });
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "<main> 1\n"));
}

test "profiler: flame graph tree merges common prefixes" {
    useTestingAllocator();
    defer restoreAllocator();
    try start(.{});
    const a = enter(1, TestLabel{ .text = "A" });
    const b = enter(2, TestLabel{ .text = "B" });
    forceSample();
    forceSample();
    exit(b);
    const c = enter(3, TestLabel{ .text = "C" });
    forceSample();
    exit(c);
    exit(a);
    forceSample();
    _ = stop();

    var graph = try FlameGraph.build(results().?, testing.allocator);
    defer graph.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 4), graph.total);
    try testing.expectEqual(@as(u32, 2), graph.max_depth);
    // <main> (4) -> A (3) -> B (2), C (1)
    const main = graph.nodes.items[graph.roots()];
    try testing.expectEqualStrings(root_label, main.label);
    try testing.expectEqual(@as(u64, 4), main.value);
    try testing.expectEqual(FlameGraph.none, main.next_sibling);
    const node_a = graph.nodes.items[main.first_child];
    try testing.expectEqualStrings("A", node_a.label);
    try testing.expectEqual(@as(u64, 3), node_a.value);
    try testing.expectEqual(FlameGraph.none, node_a.next_sibling);
    const node_b = graph.nodes.items[node_a.first_child];
    try testing.expectEqualStrings("B", node_b.label);
    try testing.expectEqual(@as(u64, 2), node_b.value);
    try testing.expectEqual(@as(u32, 2), node_b.depth);
    const node_c = graph.nodes.items[node_b.next_sibling];
    try testing.expectEqualStrings("C", node_c.label);
    try testing.expectEqual(@as(u64, 1), node_c.value);
    try testing.expectEqual(FlameGraph.none, node_c.next_sibling);
}

test "profiler: report formats follow the file extension" {
    try testing.expectEqual(Format.html, Format.fromPath("out/profile.html"));
    try testing.expectEqual(Format.html, Format.fromPath("p.HTM"));
    try testing.expectEqual(Format.collapsed, Format.fromPath("p.folded"));
    try testing.expectEqual(Format.collapsed, Format.fromPath("p.collapsed"));
    try testing.expectEqual(Format.text, Format.fromPath("p.txt"));
    try testing.expectEqual(Format.text, Format.fromPath("profile"));
}

test "profiler: text report lists hottest functions, hotspots, allocations and types" {
    useTestingAllocator();
    defer restoreAllocator();
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeReport(&w, .{});
    try testing.expectEqualStrings(no_data, w.buffered());

    try start(.{});
    const a = enter(1, TestLabel{ .text = "Object#busy" });
    spend(10 * std.time.ns_per_ms);
    noteAlloc(40);
    noteObject("Point", 56);
    forceSample();
    exit(a);
    _ = stop();
    w = .fixed(&buf);
    try writeReport(&w, .{});
    const text = w.buffered();
    try testing.expect(std.mem.startsWith(u8, text, "Fola profile: "));
    try testing.expect(std.mem.indexOf(u8, text, "CPU (by self time)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Hotspots (>= 5.0% of the time in their own code)\n   1. Object#busy: ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "on top in 100.0% of samples") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Hottest stacks (by samples)\n   100.0%        1  <main>;Object#busy\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Allocations: 1 (40 B)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "        1           56  Point (Object#busy: 1)\n") != null);
}

test "profiler: HTML report is a page with hotspots, a flame graph and tables" {
    useTestingAllocator();
    defer restoreAllocator();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeReport(&out.writer, .{ .format = .html });
    try testing.expect(std.mem.indexOf(u8, out.written(), "No profile data") != null);

    try start(.{});
    const a = enter(1, TestLabel{ .text = "Box<T>#run" });
    spend(10 * std.time.ns_per_ms);
    noteAlloc(40);
    noteObject("Point", 56);
    forceSample();
    exit(a);
    _ = stop();
    out.clearRetainingCapacity();
    try writeReport(&out.writer, .{ .format = .html });
    const html = out.written();
    try testing.expect(std.mem.startsWith(u8, html, "<!doctype html>"));
    try testing.expect(std.mem.endsWith(u8, html, "</html>\n"));
    try testing.expect(std.mem.indexOf(u8, html, "<h2>Hotspots</h2>") != null);
    try testing.expect(std.mem.indexOf(u8, html, "<li><code>Box&lt;T&gt;#run</code>: <b>") != null);
    try testing.expect(std.mem.indexOf(u8, html, "<svg class=\"flame\"") != null);
    try testing.expect(std.mem.indexOf(u8, html, "<title>Box&lt;T&gt;#run (1 samples, 100.00%)</title>") != null);
    try testing.expect(std.mem.indexOf(u8, html, "<h2>Objects allocated (by type)</h2>") != null);
    // Labels are always escaped.
    try testing.expect(std.mem.indexOf(u8, html, "Box<T>") == null);
}

test "profiler: HTML flame graph explains a profile without samples" {
    useTestingAllocator();
    defer restoreAllocator();
    try start(.{});
    _ = stop();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeReport(&out.writer, .{ .format = .html });
    try testing.expect(std.mem.indexOf(u8, out.written(), "No samples were taken") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "<svg") == null);
}
