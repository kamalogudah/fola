//! Mark-and-sweep collector for `VM`-allocated `Object`s.
//!
//! `VM.allocateObject` (see `vm.zig`) is the only allocation choke-point for
//! heap `Object`s, registering each one in `VM.allocated_objects`; `GC`
//! reclaims whichever of those are no longer reachable from
//! `VM.collectRoots()` (the operand stack, each call frame's `self`, and
//! every global — see that function's doc comment for what's deliberately
//! excluded).
//!
//! A collection has two phases:
//!
//!   1. **Mark** (`markRoots` + `traceReferences`): every root `Value` that
//!      is an `.object` gets its `Object.marked` bit set and is pushed onto
//!      `gray_stack` — a worklist of objects known reachable but not yet
//!      traced. `traceReferences` then drains that stack, and for each
//!      object walks its `ivars`, marking (and pushing) any `.object`
//!      values found there that aren't already marked. Arrays and hashes
//!      are traced the same way through a second worklist,
//!      `gray_containers`, with `visited` standing in for the mark bit
//!      they don't have — they can hold themselves (`a << a`, `h[:k] = h`),
//!      so each is walked at most once per collection. This is a DFS over
//!      the object graph using `gray_stack` as an explicit stack instead of
//!      recursion, so a long chain of ivar references (`a.b.c.d...`) can't
//!      overflow the call stack. Order doesn't affect correctness — a BFS
//!      (draining from the front instead of the back) would reach the same
//!      fixed point — only the traversal order of an otherwise-symmetric
//!      worklist changes.
//!   2. **Sweep** (`sweep`): walk `VM.allocated_objects`; anything left
//!      unmarked never had a live reference and is freed (`Object.deinit`
//!      + `allocator.destroy`) and dropped from the list; anything marked
//!      survived, has its bit cleared for the next cycle, and stays.
//!
//! `maybeCollect` is the automatic trigger `allocateObject` calls before
//! every allocation: once `bytes_allocated` reaches `byte_threshold`, it
//! runs a collection and grows `byte_threshold` relative to what's still
//! live afterward, so collections stay infrequent as a program's working
//! set grows. `bytes_allocated` is tracked directly (each `Object`
//! contributes `@sizeOf(Object)` on allocation, giving it back on sweep)
//! rather than derived from the object count, so the threshold reflects
//! actual memory pressure — the same knob would need to change shape if a
//! future `Object` grew a variable-size payload.
//!
//! `stats` is the profiling hook: every collection updates it (count of
//! collections run, objects/bytes reclaimed), so callers can observe GC
//! behavior without instrumenting `allocateObject` themselves.

const std = @import("std");
const value = @import("value");
const vm_mod = @import("vm.zig");

const VM = vm_mod.VM;
const Value = value.Value;
const Object = value.Object;
const Error = vm_mod.Error;

/// Bytes an `allocateObject` call contributes to `GC.bytes_allocated`.
/// `Object` currently has no variable-size payload of its own (`ivars` is a
/// hash map header; its buckets are allocator-tracked separately), so this
/// is exact, not an estimate.
const object_size: usize = @sizeOf(Object);

/// Cumulative counters updated by `collect` — the allocation-profiling
/// hook: read `GC.stats` any time to see how much collection has done
/// without adding separate instrumentation at call sites.
pub const Stats = struct {
    /// Number of `collect` runs so far (manual or `maybeCollect`-triggered).
    collections: usize = 0,
    /// Total objects freed by `sweep` across every collection.
    objects_freed: usize = 0,
    /// Total bytes freed by `sweep` across every collection.
    bytes_freed: usize = 0,
};

/// The tracing collector's bookkeeping for the tree-walking interpreter's
/// objects: allocation accounting, the next collection threshold, and the
/// mark phase's gray stack.
pub const GC = struct {
    /// Bytes currently attributed to live `allocated_objects` entries.
    bytes_allocated: usize = 0,
    /// `bytes_allocated` level that triggers the next automatic collection.
    byte_threshold: usize = initial_byte_threshold,
    /// Worklist of marked-but-not-yet-traced objects (mark phase).
    gray_stack: std.ArrayListUnmanaged(*Object) = .empty,
    /// Worklist of reached-but-not-yet-traced arrays and hashes.
    gray_containers: std.ArrayListUnmanaged(Value) = .empty,
    /// Arrays and hashes already reached in the current collection. VM
    /// arrays and hashes are never freed before `VM.deinit`, so this only
    /// stops the mark phase from walking one twice (or forever, for one
    /// that contains itself).
    visited: std.AutoHashMapUnmanaged(*const anyopaque, void) = .empty,
    /// Allocation-profiling counters (see `Stats`).
    stats: Stats = .{},

    /// Starting threshold (64 objects' worth), and the floor
    /// `maybeCollect` won't shrink below even if a collection frees almost
    /// everything — keeps tiny programs from collecting on every other
    /// allocation.
    pub const initial_byte_threshold: usize = 64 * object_size;
    /// How far `byte_threshold` grows past the live total a collection
    /// leaves behind, so the next collection isn't triggered almost
    /// immediately.
    pub const growth_factor: usize = 2;

    /// Free the gray stack.
    pub fn deinit(self: *GC, allocator: std.mem.Allocator) void {
        self.gray_stack.deinit(allocator);
        self.gray_containers.deinit(allocator);
        self.visited.deinit(allocator);
    }

    /// Record `object_size` bytes as newly live. Called by
    /// `VM.allocateObject` right after registering the object.
    pub fn recordAlloc(self: *GC) void {
        self.bytes_allocated += object_size;
    }

    /// Collect if `bytes_allocated` has reached `byte_threshold`, then set
    /// `byte_threshold` relative to whatever's still live afterward.
    pub fn maybeCollect(self: *GC, vm: *VM) Error!void {
        if (self.bytes_allocated < self.byte_threshold) return;
        try self.collect(vm);
        self.byte_threshold = @max(initial_byte_threshold, self.bytes_allocated * growth_factor);
    }

    /// Run one full mark-and-sweep collection unconditionally.
    pub fn collect(self: *GC, vm: *VM) Error!void {
        self.visited.clearRetainingCapacity();
        try self.markRoots(vm);
        try self.traceReferences(vm.allocator);
        self.sweep(vm);
        self.stats.collections += 1;
    }

    fn markRoots(self: *GC, vm: *VM) Error!void {
        const roots = try vm.collectRoots(vm.allocator);
        defer vm.allocator.free(roots);
        for (roots) |root| try self.markValue(vm.allocator, root);
    }

    fn markValue(self: *GC, allocator: std.mem.Allocator, v: Value) Error!void {
        switch (v) {
            .object => |obj| try self.markObject(allocator, obj),
            // The VM's arrays and hashes are never freed before `deinit`,
            // but the objects in them must survive too.
            .array => |list| try self.markContainer(allocator, list, v),
            .hash => |table| try self.markContainer(allocator, table, v),
            else => {},
        }
    }

    fn markContainer(self: *GC, allocator: std.mem.Allocator, ptr: *const anyopaque, v: Value) Error!void {
        const gop = self.visited.getOrPut(allocator, ptr) catch return error.OutOfMemory;
        if (gop.found_existing) return;
        self.gray_containers.append(allocator, v) catch return error.OutOfMemory;
    }

    fn markObject(self: *GC, allocator: std.mem.Allocator, obj: *Object) Error!void {
        if (obj.marked) return;
        obj.marked = true;
        self.gray_stack.append(allocator, obj) catch return error.OutOfMemory;
    }

    /// Drain `gray_stack` and `gray_containers`: for each object, mark
    /// whatever its ivars reference, and for each array or hash, whatever
    /// it holds (hash keys are always scalars), growing the worklists with
    /// anything newly reached until nothing's left to trace.
    fn traceReferences(self: *GC, allocator: std.mem.Allocator) Error!void {
        while (true) {
            if (self.gray_stack.pop()) |obj| {
                var it = obj.ivars.valueIterator();
                while (it.next()) |v| try self.markValue(allocator, v.*);
            } else if (self.gray_containers.pop()) |container| {
                const items = switch (container) {
                    .array => |list| list.items,
                    .hash => |table| table.entries.values(),
                    else => unreachable,
                };
                for (items) |item| try self.markValue(allocator, item);
            } else break;
        }
    }

    /// Free every unmarked object in `vm.allocated_objects`, giving back
    /// its `object_size` bytes and counting it in `stats`; clear the bit on
    /// every marked (surviving) one for the next collection.
    fn sweep(self: *GC, vm: *VM) void {
        var i: usize = 0;
        while (i < vm.allocated_objects.items.len) {
            const obj = vm.allocated_objects.items[i];
            if (obj.marked) {
                obj.marked = false;
                i += 1;
            } else {
                _ = vm.allocated_objects.swapRemove(i);
                obj.deinit(vm.allocator);
                vm.allocator.destroy(obj);
                self.bytes_allocated -= object_size;
                self.stats.objects_freed += 1;
                self.stats.bytes_freed += object_size;
            }
        }
    }
};

const testing = std.testing;
const compiler = @import("../compiler/compiler.zig");

test "collect: keeps objects only an array or hash on the stack holds" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    var list: value.Array = .empty;
    defer list.deinit(testing.allocator);
    try list.append(testing.allocator, .{ .object = try vm.allocateObject(&class) });
    var table: value.Hash = .{};
    defer table.entries.deinit(testing.allocator);
    try table.entries.put(testing.allocator, "\x00k", .{ .object = try vm.allocateObject(&class) });
    _ = try vm.allocateObject(&class); // unreachable

    try vm.stack.push(testing.allocator, .{ .array = &list });
    try vm.stack.push(testing.allocator, .{ .hash = &table });
    try vm.gc.collect(&vm);

    try testing.expectEqual(@as(usize, 2), vm.allocated_objects.items.len);
}

test "collect: traces arrays and hashes that contain themselves" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    var list: value.Array = .empty;
    defer list.deinit(testing.allocator);
    var table: value.Hash = .{};
    defer table.entries.deinit(testing.allocator);
    try list.append(testing.allocator, .{ .array = &list });
    try list.append(testing.allocator, .{ .hash = &table });
    try table.entries.put(testing.allocator, "\x00self", .{ .hash = &table });
    try table.entries.put(testing.allocator, "\x00list", .{ .array = &list });
    try table.entries.put(testing.allocator, "\x00obj", .{ .object = try vm.allocateObject(&class) });
    _ = try vm.allocateObject(&class); // unreachable

    try vm.stack.push(testing.allocator, .{ .array = &list });
    try vm.gc.collect(&vm);
    try testing.expectEqual(@as(usize, 1), vm.allocated_objects.items.len);
    // A second collection starts with a fresh `visited` set.
    try vm.gc.collect(&vm);
    try testing.expectEqual(@as(usize, 1), vm.allocated_objects.items.len);
}

test "collect: frees an object no root references" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    _ = try vm.allocateObject(&class);
    try testing.expectEqual(@as(usize, 1), vm.allocated_objects.items.len);

    try vm.gc.collect(&vm);

    try testing.expectEqual(@as(usize, 0), vm.allocated_objects.items.len);
}

test "collect: preserves an object referenced from the operand stack" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    const obj = try vm.allocateObject(&class);
    try vm.stack.push(testing.allocator, .{ .object = obj });

    try vm.gc.collect(&vm);

    try testing.expectEqual(@as(usize, 1), vm.allocated_objects.items.len);
    try testing.expectEqual(obj, vm.allocated_objects.items[0]);
}

test "collect: preserves an object referenced only through a global" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    const obj = try vm.allocateObject(&class);
    try vm.globals.put(testing.allocator, "$g", .{ .object = obj });

    try vm.gc.collect(&vm);

    try testing.expectEqual(@as(usize, 1), vm.allocated_objects.items.len);
}

test "collect: traces through an ivar to keep an indirectly-reachable object alive" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    const parent = try vm.allocateObject(&class);
    const child = try vm.allocateObject(&class);
    try parent.ivars.put(testing.allocator, "@child", .{ .object = child });

    try vm.stack.push(testing.allocator, .{ .object = parent });

    try vm.gc.collect(&vm);

    try testing.expectEqual(@as(usize, 2), vm.allocated_objects.items.len);
}

test "collect: frees an unreferenced object but keeps a rooted one in the same pass" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    const garbage = try vm.allocateObject(&class);
    _ = garbage;
    const live = try vm.allocateObject(&class);
    try vm.stack.push(testing.allocator, .{ .object = live });

    try vm.gc.collect(&vm);

    try testing.expectEqual(@as(usize, 1), vm.allocated_objects.items.len);
    try testing.expectEqual(live, vm.allocated_objects.items[0]);
}

test "collect: a cycle of objects with no external root is fully collected" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    const a = try vm.allocateObject(&class);
    const b = try vm.allocateObject(&class);
    try a.ivars.put(testing.allocator, "@next", .{ .object = b });
    try b.ivars.put(testing.allocator, "@next", .{ .object = a });

    try vm.gc.collect(&vm);

    try testing.expectEqual(@as(usize, 0), vm.allocated_objects.items.len);
}

test "maybeCollect: runs automatically once bytes_allocated reaches the threshold" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();
    vm.gc.byte_threshold = 4 * object_size;

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    var i: usize = 0;
    while (i < 4) : (i += 1) _ = try vm.allocateObject(&class);
    try testing.expectEqual(@as(usize, 4), vm.allocated_objects.items.len);
    try testing.expectEqual(4 * object_size, vm.gc.bytes_allocated);

    // The 5th allocation's `maybeCollect` check sees `bytes_allocated`
    // already at `byte_threshold`, triggering a collection first (freeing
    // all 4 unrooted objects) before allocating itself.
    _ = try vm.allocateObject(&class);
    try testing.expectEqual(@as(usize, 1), vm.allocated_objects.items.len);
    try testing.expectEqual(object_size, vm.gc.bytes_allocated);
}

test "stats: collect reports how many objects/bytes it freed, across collections" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    _ = try vm.allocateObject(&class);
    _ = try vm.allocateObject(&class);
    const kept = try vm.allocateObject(&class);
    try vm.stack.push(testing.allocator, .{ .object = kept });

    try vm.gc.collect(&vm);
    try testing.expectEqual(@as(usize, 1), vm.gc.stats.collections);
    try testing.expectEqual(@as(usize, 2), vm.gc.stats.objects_freed);
    try testing.expectEqual(2 * object_size, vm.gc.stats.bytes_freed);

    _ = try vm.allocateObject(&class);
    try vm.gc.collect(&vm);
    try testing.expectEqual(@as(usize, 2), vm.gc.stats.collections);
    try testing.expectEqual(@as(usize, 3), vm.gc.stats.objects_freed);
    try testing.expectEqual(3 * object_size, vm.gc.stats.bytes_freed);
}

test "stress: many allocations with only a few rooted survive repeated collection" {
    var chunk: compiler.Chunk = .{};
    defer chunk.deinit(testing.allocator);
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(testing.allocator, &chunk, &discarding.writer);
    defer vm.deinit();
    vm.gc.byte_threshold = 8 * object_size;

    var class = value.Class{ .name = "Foo" };
    defer class.deinit(testing.allocator);

    var i: usize = 0;
    while (i < 500) : (i += 1) {
        const obj = try vm.allocateObject(&class);
        if (i % 50 == 0) try vm.stack.push(testing.allocator, .{ .object = obj });
    }

    try vm.gc.collect(&vm);

    // 500 allocations, one rooted every 50th (i = 0, 50, ..., 450): 10 survive.
    try testing.expectEqual(@as(usize, 10), vm.allocated_objects.items.len);
    try testing.expectEqual(10 * object_size, vm.gc.bytes_allocated);
}
