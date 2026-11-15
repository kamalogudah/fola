//! A conservative mark-and-sweep heap for the tree-walking interpreter.
//!
//! `Heap.allocator()` is an ordinary `std.mem.Allocator`: the evaluator
//! allocates strings, arrays, hashes, objects and scopes from it and frees
//! what it knows is dead, exactly as with any other allocator. What the
//! evaluator can't free — values that simply become unreachable, like the old
//! string after `s = s + "x"` or an object nothing refers to any more — the
//! heap reclaims by collecting.
//!
//! The evaluator keeps values in ordinary Zig locals, slices and containers
//! with no record of which are live, so the collector is *conservative*, in
//! the same way as CRuby's and the Boehm collector's scanning of the C stack:
//!
//!   1. **Mark.** Every pointer-sized, aligned word between the current stack
//!      pointer and the base of the stack (plus the callee-saved registers,
//!      spilled first, and any `addRoot` ranges) that holds the address of an
//!      allocated block — anywhere inside it, since slices point into the
//!      middle of strings and hash maps point past their headers — marks that
//!      block. Marked blocks are scanned for more pointers in turn, until no
//!      new block is found.
//!   2. **Sweep.** Every allocated block left unmarked is freed.
//!
//! A word that only looks like a pointer keeps a dead block alive, which costs
//! memory but never correctness. What the collector can't see, though, is
//! memory outside this heap and the stack it scans: another OS thread's stack,
//! or memory a C library holds on to. While either might hold pointers into
//! the heap, `blockCollection()` turns collection off for good (the heap then
//! behaves like a plain allocator). The interpreter calls it when it starts
//! its first `Thread`, `Fiber` or actor, and when it loads an FFI library or a
//! native extension.
//!
//! Layout: allocations of up to `large_threshold` bytes come from
//! `chunk_size`-aligned chunks, each split into equal blocks of one size
//! class, with an allocated bit and a mark bit per block; a pointer's chunk is
//! found by masking off its low bits. Larger allocations get their own pages
//! and are found by binary search. Blocks the collector frees are zeroed
//! when they're next allocated, as is the slack past each allocation's
//! length, so stale pointers in unused capacity don't keep garbage alive. (A block freed explicitly is reused as
//! it is: zeroing every scope a call frees would cost more than it saves.)

const std = @import("std");
const builtin = @import("builtin");
const profiler = @import("profiler.zig");

/// Size and alignment of a small-object chunk.
pub const chunk_size: usize = 256 * 1024;
/// Allocations above this many bytes (or needing more than 16-byte
/// alignment) get pages of their own.
pub const large_threshold: usize = 128 * 1024;
/// The heap size (bytes in allocated blocks) that triggers the first
/// collection; later ones trigger at twice what the previous one left, but
/// never below this.
pub const min_threshold: usize = 8 * 1024 * 1024;

const size_classes = [_]u32{
    16,    32,    48,    64,    80,    96,    112,   128,
    160,   192,   224,   256,   320,   384,   448,   512,
    640,   768,   896,   1024,  1280,  1536,  1792,  2048,
    2560,  3072,  3584,  4096,  5120,  6144,  7168,  8192,
    10240, 12288, 14336, 16384, 20480, 24576, 28672, 32768,
    40960, 49152, 57344, 65536, 81920, 98304, 114688, 131072,
};

/// `class_for[(len + 15) / 16]` is the smallest size class that fits `len`.
const class_for = blk: {
    @setEvalBranchQuota(100_000);
    var table: [large_threshold / 16 + 1]u8 = undefined;
    var class: usize = 0;
    for (&table, 0..) |*entry, units| {
        while (size_classes[class] < units * 16) class += 1;
        entry.* = class;
    }
    break :blk table;
};

const max_blocks = chunk_size / 16;
const bit_words = max_blocks / 64;

/// Whether `collect` can find this target's stack and registers.
pub const supported = builtin.link_libc and switch (builtin.os.tag) {
    .linux, .macos => true,
    else => false,
};

var collection_blocked: bool = false;

/// Turn off collection in every heap for the rest of the process, because
/// something the collector can't scan (another thread's stack, a C
/// library) may now hold pointers into it.
pub fn blockCollection() void {
    collection_blocked = true;
}

/// Undo `blockCollection` between tests, once whatever blocked it is gone.
pub fn unblockCollectionForTesting() void {
    collection_blocked = false;
}

/// Whether `blockCollection` has disabled collection for this process.
pub fn collectionBlocked() bool {
    return collection_blocked;
}

/// The stack of another OS thread that runs code on a heap, one thread at a
/// time (the interpreter's global lock). While that thread is parked, waiting
/// for its turn, it records where its live stack lies, with the registers
/// spilled into it, and a collection by the running thread scans that range
/// too. A thread that isn't parked is the running one, whose stack
/// `collect` scans anyway.
pub const ForeignStack = struct {
    /// The lowest address that may hold a live value, and one past the
    /// highest address of the stack. Only `[low, high)` is read, and only
    /// while `parked`.
    low: usize = 0,
    high: usize = 0,
    parked: bool = false,
};

const Chunk = struct {
    base: usize,
    class: u8,
    block_size: u32,
    count: u32,
    live: u32 = 0,
    allocated: [bit_words]u64 = @splat(0),
    marked: [bit_words]u64 = @splat(0),
    /// Blocks a collection freed, which still hold their old contents. Each
    /// is zeroed when it's next allocated, rather than during the sweep:
    /// that skips blocks never reused, and the memory is then about to be
    /// written anyway.
    dirty: [bit_words]u64 = @splat(0),

    /// `ceil(2^40 / block_size)`: multiplying an offset below `chunk_size`
    /// by it and shifting right 40 divides by `block_size` exactly (the
    /// rounding error stays below `1 / block_size`), sparing a `div`.
    reciprocal: u64,

    fn reciprocalOf(block_size: u32) u64 {
        return ((@as(u64, 1) << 40) + block_size - 1) / block_size;
    }

    /// The index of the block holding `address`, which is in this chunk.
    inline fn indexOf(self: *const Chunk, address: usize) usize {
        return @intCast(((address - self.base) * self.reciprocal) >> 40);
    }

    fn isSet(bits: *const [bit_words]u64, i: usize) bool {
        return bits[i / 64] & (@as(u64, 1) << @intCast(i % 64)) != 0;
    }

    fn set(bits: *[bit_words]u64, i: usize) void {
        bits[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    }

    fn clear(bits: *[bit_words]u64, i: usize) void {
        bits[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
    }
};

/// Finds the chunk holding an address in two loads: a two-level table over
/// the 48-bit user address space, one slot per `chunk_size` of it. Leaves
/// are allocated as chunks appear in their range.
const ChunkMap = struct {
    const address_bits = 48;
    const chunk_bits = std.math.log2_int(usize, chunk_size);
    const leaf_bits = (address_bits - chunk_bits) / 2;
    const top_bits = address_bits - chunk_bits - leaf_bits;
    const Leaf = [1 << leaf_bits]?*Chunk;

    top: [1 << top_bits]?*Leaf = @splat(null),

    inline fn get(self: *const ChunkMap, address: usize) ?*Chunk {
        if (address >> address_bits != 0) return null;
        const slot = address >> chunk_bits;
        const leaf = self.top[slot >> leaf_bits] orelse return null;
        return leaf[slot & ((1 << leaf_bits) - 1)];
    }

    fn put(self: *ChunkMap, backing: std.mem.Allocator, base: usize, chunk: ?*Chunk) !void {
        std.debug.assert(base >> address_bits == 0);
        const slot = base >> chunk_bits;
        const leaf = self.top[slot >> leaf_bits] orelse blk: {
            const leaf = try backing.create(Leaf);
            leaf.* = @splat(null);
            self.top[slot >> leaf_bits] = leaf;
            break :blk leaf;
        };
        leaf[slot & ((1 << leaf_bits) - 1)] = chunk;
    }

    fn deinit(self: *ChunkMap, backing: std.mem.Allocator) void {
        for (self.top) |leaf| if (leaf) |l| backing.destroy(l);
    }
};

const Large = struct {
    base: usize,
    len: usize,
    alignment: std.mem.Alignment,
    marked: bool = false,
};

const FreeBlock = struct {
    next: ?*FreeBlock,
};

/// Running totals a `Heap` keeps (`GC.stat`).
pub const Stats = struct {
    collections: usize = 0,
    bytes_freed: usize = 0,
    /// Bytes in allocated blocks after the latest collection.
    bytes_live: usize = 0,
    /// Most bytes ever held in allocated blocks at once.
    peak_bytes: usize = 0,
    /// Nanoseconds spent collecting, in total.
    pause_ns: u64 = 0,
};

/// A conservative mark-and-sweep heap: size-classed chunks for small blocks
/// plus individually tracked large blocks. Roots are found by scanning the
/// stack (and registered ranges) for anything that looks like a pointer into
/// the heap.
pub const Heap = struct {
    /// Holds the heap's own bookkeeping, which is never scanned.
    backing: std.mem.Allocator,
    /// One past the highest address of the stack being scanned.
    stack_base: usize,
    chunk_map: ChunkMap = .{},
    chunks: std.ArrayList(*Chunk) = .empty,
    /// Sorted by `base`.
    large: std.ArrayList(Large) = .empty,
    free_lists: [size_classes.len]?*FreeBlock = @splat(null),
    /// Every address in the heap lies in `[low, high)`.
    low: usize = std.math.maxInt(usize),
    high: usize = 0,
    bytes_allocated: usize = 0,
    threshold: usize = min_threshold,
    /// Collect once per this many allocations, for testing (0: never).
    stress_interval: usize = 0,
    stress_count: usize = 0,
    enabled: bool = supported,
    /// Extra ranges scanned as roots (see `addRoot`).
    roots: std.ArrayList([]const u8) = .empty,
    /// The stacks of other OS threads that run code on this heap, one at a
    /// time (see `ForeignStack`).
    foreign_stacks: std.ArrayList(*ForeignStack) = .empty,
    /// Called after each sweep, so weak references can drop freed blocks.
    after_sweep: ?struct { context: *anyopaque, func: *const fn (context: *anyopaque, heap: *Heap) void } = null,
    mark_stack: std.ArrayList([]const u8) = .empty,
    stats: Stats = .{},

    /// A heap scanning the calling thread's stack for roots. `stack_base`
    /// bounds that stack where the thread library can't tell: an address
    /// above every frame that may hold heap pointers, such as
    /// `@frameAddress()` in `main`.
    ///
    /// The heap lives in `backing`, not on the stack: its own fields (free
    /// list heads, address bounds) would otherwise be scanned as roots.
    pub fn create(backing: std.mem.Allocator, stack_base: usize) !*Heap {
        const self = try backing.create(Heap);
        self.* = .{ .backing = backing, .stack_base = threadStackBase() orelse stack_base };
        return self;
    }

    /// Free every block and the heap itself.
    pub fn destroy(self: *Heap) void {
        const backing = self.backing;
        self.deinit();
        backing.destroy(self);
    }

    fn deinit(self: *Heap) void {
        for (self.chunks.items) |chunk| {
            std.heap.page_allocator.rawFree(@as([*]u8, @ptrFromInt(chunk.base))[0..chunk_size], .fromByteUnits(chunk_size), @returnAddress());
            self.backing.destroy(chunk);
        }
        self.chunks.deinit(self.backing);
        self.chunk_map.deinit(self.backing);
        for (self.large.items) |large| {
            std.heap.page_allocator.rawFree(@as([*]u8, @ptrFromInt(large.base))[0..large.len], large.alignment, @returnAddress());
        }
        self.large.deinit(self.backing);
        self.roots.deinit(self.backing);
        self.foreign_stacks.deinit(self.backing);
        self.mark_stack.deinit(self.backing);
        self.* = undefined;
    }

    /// An allocator whose blocks are garbage collected.
    pub fn allocator(self: *Heap) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Scan `range` as a root on every collection, for memory outside the
    /// heap and stack that may hold the only reference to a heap block.
    pub fn addRoot(self: *Heap, range: []const u8) !void {
        try self.roots.append(self.backing, range);
    }

    /// Scan `stack` on every collection while it's parked (see
    /// `ForeignStack`). The caller keeps `stack` alive until
    /// `removeForeignStack`.
    pub fn addForeignStack(self: *Heap, stack: *ForeignStack) !void {
        try self.foreign_stacks.append(self.backing, stack);
    }

    /// Stop scanning `stack`, e.g. once its thread has finished.
    pub fn removeForeignStack(self: *Heap, stack: *ForeignStack) void {
        for (self.foreign_stacks.items, 0..) |entry, i| {
            if (entry == stack) {
                _ = self.foreign_stacks.swapRemove(i);
                return;
            }
        }
    }

    /// Whether `ptr` is inside a block that is currently allocated.
    pub fn isAllocated(self: *const Heap, ptr: *const anyopaque) bool {
        const address = @intFromPtr(ptr);
        if (self.chunk_map.get(address)) |chunk| {
            const index = chunk.indexOf(address);
            return index < chunk.count and Chunk.isSet(&chunk.allocated, index);
        }
        return self.findLarge(address) != null;
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *Heap = @ptrCast(@alignCast(context));
        self.maybeCollect();
        profiler.noteAlloc(len);
        if (len <= large_threshold and alignment.toByteUnits() <= 16) return self.allocSmall(len);
        return self.allocLarge(len, alignment);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = alignment;
        _ = ret_addr;
        const self: *Heap = @ptrCast(@alignCast(context));
        const address = @intFromPtr(memory.ptr);
        if (self.chunk_map.get(address)) |chunk| return new_len <= chunk.block_size;
        const index = self.findLarge(address) orelse unreachable;
        const large = &self.large.items[index];
        // Only within the pages already mapped (zeroed when they were).
        if (new_len == 0 or new_len > std.mem.alignForward(usize, large.len, std.heap.pageSize())) return false;
        if (new_len > large.len) self.noteAllocated(new_len - large.len) else self.bytes_allocated -= large.len - new_len;
        large.len = new_len;
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(context, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        const self: *Heap = @ptrCast(@alignCast(context));
        const address = @intFromPtr(memory.ptr);
        if (self.chunk_map.get(address)) |chunk| {
            const index = chunk.indexOf(address);
            std.debug.assert(Chunk.isSet(&chunk.allocated, index));
            Chunk.clear(&chunk.allocated, index);
            chunk.live -= 1;
            self.bytes_allocated -= chunk.block_size;
            const block: *FreeBlock = @ptrFromInt(chunk.base + index * chunk.block_size);
            block.next = self.free_lists[chunk.class];
            self.free_lists[chunk.class] = block;
            return;
        }
        const index = self.findLarge(address) orelse unreachable;
        const large = self.large.orderedRemove(index);
        self.bytes_allocated -= large.len;
        std.heap.page_allocator.rawFree(@as([*]u8, @ptrFromInt(large.base))[0..large.len], large.alignment, @returnAddress());
    }

    fn allocSmall(self: *Heap, len: usize) ?[*]u8 {
        const class = class_for[(len + 15) / 16];
        const block = self.free_lists[class] orelse blk: {
            self.addChunk(class) catch return null;
            break :blk self.free_lists[class].?;
        };
        self.free_lists[class] = block.next;
        const address = @intFromPtr(block);
        const chunk = self.chunk_map.get(address).?;
        const index = chunk.indexOf(address);
        Chunk.set(&chunk.allocated, index);
        chunk.live += 1;
        self.noteAllocated(chunk.block_size);
        const bytes: [*]u8 = @ptrCast(block);
        // A block the collector freed is cleared whole, so stale pointers in
        // bytes the caller never writes (an ArrayList's spare capacity) can't
        // keep garbage alive. Otherwise the caller writes the first `len`
        // bytes; clear the slack after them.
        if (Chunk.isSet(&chunk.dirty, index)) {
            Chunk.clear(&chunk.dirty, index);
            zeroWords(bytes, 0, chunk.block_size);
        } else zeroWords(bytes, len, chunk.block_size);
        return bytes;
    }

    fn addChunk(self: *Heap, class: u8) !void {
        const memory = std.heap.page_allocator.rawAlloc(chunk_size, .fromByteUnits(chunk_size), @returnAddress()) orelse return error.OutOfMemory;
        errdefer std.heap.page_allocator.rawFree(memory[0..chunk_size], .fromByteUnits(chunk_size), @returnAddress());
        const chunk = try self.backing.create(Chunk);
        errdefer self.backing.destroy(chunk);
        const block_size = size_classes[class];
        chunk.* = .{ .base = @intFromPtr(memory), .class = class, .block_size = block_size, .count = @intCast(chunk_size / block_size), .reciprocal = Chunk.reciprocalOf(block_size) };
        try self.chunks.append(self.backing, chunk);
        errdefer _ = self.chunks.pop();
        try self.chunk_map.put(self.backing, chunk.base, chunk);
        self.low = @min(self.low, chunk.base);
        self.high = @max(self.high, chunk.base + chunk_size);
        self.pushFreeBlocks(chunk);
    }

    /// Put `chunk`'s unallocated blocks on its class's free list, in address
    /// order, so consecutive allocations stay close together.
    fn pushFreeBlocks(self: *Heap, chunk: *Chunk) void {
        var i: usize = chunk.count;
        while (i > 0) {
            i -= 1;
            if (Chunk.isSet(&chunk.allocated, i)) continue;
            const block: *FreeBlock = @ptrFromInt(chunk.base + i * chunk.block_size);
            block.next = self.free_lists[chunk.class];
            self.free_lists[chunk.class] = block;
        }
    }

    fn allocLarge(self: *Heap, len: usize, alignment: std.mem.Alignment) ?[*]u8 {
        const memory = std.heap.page_allocator.rawAlloc(len, alignment, @returnAddress()) orelse return null;
        const base = @intFromPtr(memory);
        const index = std.sort.lowerBound(Large, self.large.items, base, orderLarge);
        self.large.insert(self.backing, index, .{ .base = base, .len = len, .alignment = alignment }) catch {
            std.heap.page_allocator.rawFree(memory[0..len], alignment, @returnAddress());
            return null;
        };
        self.low = @min(self.low, base);
        self.high = @max(self.high, base + len);
        self.noteAllocated(len);
        return memory;
    }

    fn orderLarge(base: usize, large: Large) std.math.Order {
        return std.math.order(base, large.base);
    }

    fn findLarge(self: *const Heap, address: usize) ?usize {
        const items = self.large.items;
        // The last block starting at or before `address`.
        const after = std.sort.upperBound(Large, items, address, orderLarge);
        if (after == 0) return null;
        const large = items[after - 1];
        return if (address < large.base + large.len) after - 1 else null;
    }

    fn noteAllocated(self: *Heap, bytes: usize) void {
        self.bytes_allocated += bytes;
        self.stats.peak_bytes = @max(self.stats.peak_bytes, self.bytes_allocated);
    }

    inline fn maybeCollect(self: *Heap) void {
        if (!self.enabled or collection_blocked) return;
        if (self.stress_interval != 0) {
            self.stress_count += 1;
            if (self.stress_count < self.stress_interval) return;
            self.stress_count = 0;
        } else if (self.bytes_allocated < self.threshold) return;
        self.collect();
    }

    /// Run a full collection now (if collection is enabled and not blocked).
    pub fn collect(self: *Heap) void {
        if (!self.enabled or collection_blocked or !supported) return;
        var registers: RegisterSpill align(16) = undefined;
        spillRegisters(&registers);
        self.collectFrom(@intFromPtr(&registers));
    }

    noinline fn collectFrom(self: *Heap, stack_top: usize) void {
        var start: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &start);

        self.scanRange(stack_top, self.stack_base);
        for (self.foreign_stacks.items) |stack| {
            if (@atomicLoad(bool, &stack.parked, .acquire) and stack.low < stack.high) self.scanRange(stack.low, stack.high);
        }
        for (self.roots.items) |root| self.scanRange(@intFromPtr(root.ptr), @intFromPtr(root.ptr) + root.len);
        while (self.mark_stack.pop()) |block| self.scanRange(@intFromPtr(block.ptr), @intFromPtr(block.ptr) + block.len);

        const before = self.bytes_allocated;
        self.sweep();
        self.stats.collections += 1;
        self.stats.bytes_freed += before - self.bytes_allocated;
        self.stats.bytes_live = self.bytes_allocated;
        // Let the heap grow to twice what survived before collecting again.
        self.threshold = @max(min_threshold, 2 * self.bytes_allocated);
        if (self.after_sweep) |hook| hook.func(hook.context, self);

        var end: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &end);
        const elapsed = (@as(i128, end.sec) - start.sec) * std.time.ns_per_s + (end.nsec - start.nsec);
        self.stats.pause_ns += @intCast(@max(elapsed, 0));
    }

    /// Mark every block that an aligned word in `[from, to)` points into.
    fn scanRange(self: *Heap, from: usize, to: usize) void {
        var address = std.mem.alignForward(usize, from, @alignOf(usize));
        while (address + @sizeOf(usize) <= to) : (address += @sizeOf(usize)) {
            const word = @as(*const usize, @ptrFromInt(address)).*;
            if (word >= self.low and word < self.high) self.markAddress(word);
        }
    }

    fn markAddress(self: *Heap, address: usize) void {
        if (self.chunk_map.get(address)) |chunk| {
            const index = chunk.indexOf(address);
            if (index >= chunk.count or !Chunk.isSet(&chunk.allocated, index) or Chunk.isSet(&chunk.marked, index)) return;
            Chunk.set(&chunk.marked, index);
            const block: [*]const u8 = @ptrFromInt(chunk.base + index * chunk.block_size);
            self.pushMarked(block[0..chunk.block_size]);
            return;
        }
        const index = self.findLarge(address) orelse return;
        const large = &self.large.items[index];
        if (large.marked) return;
        large.marked = true;
        const block: [*]const u8 = @ptrFromInt(large.base);
        self.pushMarked(block[0..large.len]);
    }

    fn pushMarked(self: *Heap, block: []const u8) void {
        self.mark_stack.append(self.backing, block) catch {
            // Without room to defer it, scan the block right away.
            self.scanRange(@intFromPtr(block.ptr), @intFromPtr(block.ptr) + block.len);
        };
    }

    fn sweep(self: *Heap) void {
        self.free_lists = @splat(null);
        // Count what survives first: that sets the next threshold, and so
        // how many empty chunks are worth keeping.
        var live_bytes: usize = 0;
        for (self.chunks.items) |chunk| {
            var live: u32 = 0;
            for (&chunk.allocated, &chunk.marked) |allocated, marked| live += @popCount(allocated & marked);
            chunk.live = live;
            live_bytes += @as(usize, live) * chunk.block_size;
        }
        for (self.large.items) |large| {
            if (large.marked) live_bytes += large.len;
        }
        // The heap grows to the next threshold before collecting again, so
        // keeping empty chunks up to that much saves unmapping them now only
        // to map (and page-fault in) the same amount again before then. It
        // doesn't raise the peak, which the heap reaches either way.
        const reuse_budget = @max(min_threshold, 2 * live_bytes) - live_bytes;
        var kept_bytes: usize = 0;

        var i: usize = 0;
        while (i < self.chunks.items.len) {
            const chunk = self.chunks.items[i];
            const keep = chunk.live > 0 or kept_bytes + chunk_size <= reuse_budget;
            if (chunk.live == 0 and keep) kept_bytes += chunk_size;
            for (&chunk.allocated, &chunk.marked, &chunk.dirty) |*allocated, *marked, *dirty| {
                const dead = allocated.* & ~marked.*;
                self.bytes_allocated -= @popCount(dead) * @as(usize, chunk.block_size);
                // `allocSmall` clears these before reusing them.
                dirty.* |= dead;
                allocated.* &= marked.*;
                marked.* = 0;
            }
            if (keep) {
                self.pushFreeBlocks(chunk);
                i += 1;
                continue;
            }
            self.chunk_map.put(self.backing, chunk.base, null) catch unreachable;
            _ = self.chunks.swapRemove(i);
            std.heap.page_allocator.rawFree(@as([*]u8, @ptrFromInt(chunk.base))[0..chunk_size], .fromByteUnits(chunk_size), @returnAddress());
            self.backing.destroy(chunk);
        }

        var kept_large: usize = 0;
        for (self.large.items) |large| {
            if (large.marked) {
                self.large.items[kept_large] = large;
                self.large.items[kept_large].marked = false;
                kept_large += 1;
            } else {
                self.bytes_allocated -= large.len;
                std.heap.page_allocator.rawFree(@as([*]u8, @ptrFromInt(large.base))[0..large.len], large.alignment, @returnAddress());
            }
        }
        self.large.shrinkRetainingCapacity(kept_large);
    }
};

/// Zero `block[from..to]`, a 16-byte-aligned block, rounding `from` down to
/// a word (the bytes before `from` haven't been written yet either). Written
/// as word stores LLVM won't turn into a `memset` call, which here would go
/// to compiler-rt's byte-at-a-time version.
inline fn zeroWords(block: [*]u8, from: usize, to: usize) void {
    const words: [*]volatile usize = @ptrCast(@alignCast(block));
    var i = from / @sizeOf(usize);
    while (i < to / @sizeOf(usize)) : (i += 1) words[i] = 0;
}

/// Room for a `ucontext_t` on every supported target.
pub const RegisterSpill = [2048]u8;

extern "c" fn getcontext(context: *align(16) RegisterSpill) c_int;

/// Store the registers in `spill`, which lives on the stack, so pointers only
/// a caller's callee-saved register holds get scanned too. (Caller-saved
/// registers live across a call are on the stack already.) Unlike `setjmp`,
/// `getcontext` stores them as they are, without glibc's pointer mangling.
///
/// musl has no `getcontext`, so on musl the callee-saved registers are
/// stored directly (those are the only ones a caller can't have spilled).
pub fn spillRegisters(spill: *align(16) RegisterSpill) void {
    if (comptime builtin.abi.isMusl()) {
        const words: *[16]usize = @ptrCast(spill);
        switch (builtin.cpu.arch) {
            .x86_64 => asm volatile (
                \\movq %%rbx, 0(%%rdi)
                \\movq %%rbp, 8(%%rdi)
                \\movq %%r12, 16(%%rdi)
                \\movq %%r13, 24(%%rdi)
                \\movq %%r14, 32(%%rdi)
                \\movq %%r15, 40(%%rdi)
                :
                : [w] "{rdi}" (words),
                : .{ .memory = true }),
            .aarch64 => asm volatile (
                \\stp x19, x20, [x9, #0]
                \\stp x21, x22, [x9, #16]
                \\stp x23, x24, [x9, #32]
                \\stp x25, x26, [x9, #48]
                \\stp x27, x28, [x9, #64]
                \\stp x29, x30, [x9, #80]
                :
                : [w] "{x9}" (words),
                : .{ .memory = true }),
            else => @compileError("spillRegisters: no register spill for musl on " ++ @tagName(builtin.cpu.arch)),
        }
        return;
    }
    _ = getcontext(spill);
}

extern "c" fn pthread_getattr_np(thread: std.c.pthread_t, attr: *std.c.pthread_attr_t) c_int;
extern "c" fn pthread_attr_getstack(attr: *const std.c.pthread_attr_t, stack_addr: *?*anyopaque, stack_size: *usize) c_int;
extern "c" fn pthread_attr_destroy(attr: *std.c.pthread_attr_t) c_int;
extern "c" fn pthread_get_stackaddr_np(thread: std.c.pthread_t) ?*anyopaque;

/// The highest address of the calling thread's stack, where the thread
/// library reports it.
pub fn threadStackBase() ?usize {
    if (!builtin.link_libc) return null;
    switch (builtin.os.tag) {
        .linux => {
            var attr: std.c.pthread_attr_t = undefined;
            if (pthread_getattr_np(std.c.pthread_self(), &attr) != 0) return null;
            defer _ = pthread_attr_destroy(&attr);
            var stack_addr: ?*anyopaque = null;
            var stack_size: usize = 0;
            if (pthread_attr_getstack(&attr, &stack_addr, &stack_size) != 0) return null;
            return @intFromPtr(stack_addr orelse return null) + stack_size;
        },
        .macos => return @intFromPtr(pthread_get_stackaddr_np(std.c.pthread_self()) orelse return null),
        else => return null,
    }
}

// ---------------------------------------------------------------------------
// Tests
//
// A conservative collector keeps any block a stale stack word still points
// to, so tests that expect a block to be freed build it in a `noinline`
// helper, keep only a disguised copy of its address, and wipe the dead stack
// below them before collecting.
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A heap whose chunks start with a block for each size class the tests use,
/// so the blocks under test never sit at a chunk's base address, which a
/// leftover register or the heap's own bounds may still hold.
///
/// Tests elsewhere in the same binary (threads, FFI) may have blocked
/// collection for the process; these tests run with it unblocked again.
fn testHeap() !*Heap {
    unblockCollectionForTesting();
    const heap = try Heap.create(testing.allocator, @frameAddress());
    for ([_]usize{ 8, 32, 40, 200 }) |len| _ = try heap.allocator().alloc(u8, len);
    return heap;
}

/// A pointer stored as its complement, which the scan doesn't recognize.
const Hidden = struct {
    bits: usize,
    fn hide(ptr: anytype) Hidden {
        return .{ .bits = ~@intFromPtr(ptr) };
    }
    fn get(self: Hidden, comptime T: type) T {
        return @ptrFromInt(~self.bits);
    }
};

/// `heap.isAllocated` on a hidden pointer, without leaving the real address
/// in the caller's frame (safe builds keep every temporary in a stack slot).
noinline fn isLive(heap: *Heap, hidden: Hidden) bool {
    return heap.isAllocated(hidden.get(*u8));
}

noinline fn wipeStack() void {
    var buffer: [32 * 1024]u8 = undefined;
    @memset(&buffer, 0);
    std.mem.doNotOptimizeAway(&buffer);
}

noinline fn collectClean(heap: *Heap) void {
    wipeStack();
    heap.collect();
}

/// Allocate `len` bytes of garbage and return the block hidden. This runs
/// well below its caller, so the pointers the allocator leaves in dead stack
/// slots sit below where `collectClean` and `collect` later have their frames
/// (whose unwritten slots the scan would see), in the range `wipeStack`
/// clears.
noinline fn hiddenGarbage(a: std.mem.Allocator, len: usize) !Hidden {
    var pad: [8 * 1024]u8 = undefined;
    std.mem.doNotOptimizeAway(&pad);
    return hiddenGarbageHere(a, len);
}

noinline fn hiddenGarbageHere(a: std.mem.Allocator, len: usize) !Hidden {
    const memory = try a.alloc(u8, len);
    @memset(memory, 0x5a);
    return .hide(memory.ptr);
}

test "allocations come back with zeroed slack and can be freed and reused" {
    if (!supported) return error.SkipZigTest;
    const heap = try testHeap();
    defer heap.destroy();
    const a = heap.allocator();
    const before = heap.bytes_allocated;
    // `rawAlloc`: in safe builds `Allocator.alloc` fills memory with
    // `undefined` bytes after the heap has zeroed it.
    const first = a.rawAlloc(40, .@"1", @returnAddress()).?[0..40];
    @memset(first, 0xaa);
    a.rawFree(first, .@"1", @returnAddress());
    const second = a.rawAlloc(40, .@"1", @returnAddress()).?[0..40];
    defer a.rawFree(second, .@"1", @returnAddress());
    try testing.expectEqual(first.ptr, second.ptr);
    // Bytes 40..48 are the 48-byte block's slack.
    for (second.ptr[40..48]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    try testing.expectEqual(before + 48, heap.bytes_allocated);
}

test "collect frees unreachable blocks and keeps reachable ones" {
    if (!supported) return error.SkipZigTest;
    const heap = try testHeap();
    defer heap.destroy();
    const a = heap.allocator();

    const kept = try a.create([4]usize);
    kept.* = .{ 1, 2, 3, 4 };
    var dead: [100]Hidden = undefined;
    for (&dead) |*hidden| hidden.* = try hiddenGarbage(a, 32);
    for (dead) |hidden| try testing.expect(isLive(heap, hidden));

    collectClean(heap);
    std.mem.doNotOptimizeAway(kept);
    try testing.expect(heap.isAllocated(kept));
    // A register may still pin the odd block; nearly all must be gone.
    var survivors: usize = 0;
    for (dead) |hidden| {
        if (isLive(heap, hidden)) survivors += 1;
    }
    try testing.expect(survivors <= 2);
    try testing.expectEqual(@as(usize, 1), heap.stats.collections);
    try testing.expectEqual([4]usize{ 1, 2, 3, 4 }, kept.*);
}

const Node = struct { next: ?*Node, text: []const u8 };

/// head -> tail -> a slice into the middle of a 100-byte string.
noinline fn buildChain(a: std.mem.Allocator, root: *[1]usize) ![3]Hidden {
    const text = try a.alloc(u8, 100);
    @memcpy(text[0..5], "hello");
    const tail = try a.create(Node);
    tail.* = .{ .next = null, .text = text[2..5] };
    const head = try a.create(Node);
    head.* = .{ .next = tail, .text = "" };
    root[0] = @intFromPtr(head);
    return .{ .hide(head), .hide(tail), .hide(text.ptr) };
}

noinline fn chainText(tail: Hidden) bool {
    return std.mem.eql(u8, tail.get(*Node).text, "llo");
}

test "collect follows pointers between blocks, including interior ones" {
    if (!supported) return error.SkipZigTest;
    const heap = try testHeap();
    defer heap.destroy();

    // Each chain is reachable only through its `roots` slot, which `addRoot`
    // makes the heap scan.
    var roots: [100]usize = @splat(0);
    try heap.addRoot(std.mem.sliceAsBytes(&roots));
    var chains: [100][3]Hidden = undefined;
    for (&chains, 0..) |*chain, i| chain.* = try buildChain(heap.allocator(), roots[i..][0..1]);

    collectClean(heap);
    for (chains) |chain| {
        for (chain) |hidden| try testing.expect(isLive(heap, hidden));
        try testing.expect(chainText(chain[1]));
    }

    @memset(&roots, 0);
    collectClean(heap);
    // A register may still pin the odd block; nearly all must be gone.
    var survivors: usize = 0;
    for (chains) |chain| for (chain) |hidden| {
        if (isLive(heap, hidden)) survivors += 1;
    };
    try testing.expect(survivors <= 6);
}

test "large blocks are tracked and resized in place" {
    if (!supported) return error.SkipZigTest;
    const heap = try testHeap();
    defer heap.destroy();
    const a = heap.allocator();

    const before = heap.bytes_allocated;
    const big = try a.alloc(u8, 200_000);
    try testing.expect(heap.isAllocated(&big[150_000]));
    try testing.expect(a.resize(big, 200_100));
    try testing.expect(!a.resize(big, 400_000));
    var grown = big;
    grown.len = 200_100;
    a.free(grown);
    try testing.expectEqual(before, heap.bytes_allocated);
}

// Kept apart from the resize test: a freed large block's address is handed
// straight back by mmap, so a live local still holding it would pin the
// first "dead" block below.
test "large blocks are collected" {
    if (!supported) return error.SkipZigTest;
    const heap = try testHeap();
    defer heap.destroy();
    const a = heap.allocator();

    var dead: [20]Hidden = undefined;
    for (&dead) |*hidden| hidden.* = try hiddenGarbage(a, 200_000);
    collectClean(heap);
    // Each block spans 200KB of address space, so a stale word left in the
    // test runner's frames (above what `wipeStack` clears) by an earlier
    // test whose mmap region was recycled can pin one. Most must be gone.
    var survivors: usize = 0;
    for (dead) |hidden| {
        if (isLive(heap, hidden)) survivors += 1;
    }
    try testing.expect(survivors <= 4);
}

test "block indexes by reciprocal match division for every class and offset" {
    for (size_classes) |block_size| {
        const chunk: Chunk = .{ .base = 0, .class = 0, .block_size = block_size, .count = 0, .reciprocal = Chunk.reciprocalOf(block_size) };
        var offset: usize = 0;
        while (offset < chunk_size) : (offset += 1) {
            if (chunk.indexOf(offset) != offset / block_size) return error.TestUnexpectedResult;
        }
    }
}

test "a disabled heap never collects" {
    if (!supported) return error.SkipZigTest;
    const heap = try testHeap();
    defer heap.destroy();
    heap.enabled = false;
    const dead = try hiddenGarbage(heap.allocator(), 8);
    collectClean(heap);
    try testing.expect(isLive(heap, dead));
}

test "collect keeps empty chunks for reuse up to the next threshold" {
    if (!supported) return error.SkipZigTest;
    const heap = try testHeap();
    defer heap.destroy();
    const a = heap.allocator();

    // About 4 MiB of 40 KiB blocks: garbage spread over a few dozen chunks.
    var dead: [100]Hidden = undefined;
    for (&dead) |*hidden| hidden.* = try hiddenGarbage(a, 40_000);
    const chunks = heap.chunks.items.len;
    collectClean(heap);
    // All of them fit under the next threshold, so none were unmapped, and
    // allocating as much again maps no new chunks and gets memory the sweep
    // zeroed (past the first word, which holds the free list's link until the
    // caller writes it).
    try testing.expectEqual(chunks, heap.chunks.items.len);
    for (0..100) |_| {
        const block = a.rawAlloc(40_000, .@"1", @returnAddress()).?;
        for (block[@sizeOf(usize)..40_000]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    }
    try testing.expectEqual(chunks, heap.chunks.items.len);

    // Past the threshold's worth, empty chunks go back to the system.
    for (0..600) |_| _ = try hiddenGarbage(a, 40_000);
    collectClean(heap);
    try testing.expect(heap.chunks.items.len * chunk_size <= 2 * min_threshold);
}

test "allocation collects at the threshold, keeping memory bounded" {
    if (!supported) return error.SkipZigTest;
    const heap = try testHeap();
    defer heap.destroy();
    const a = heap.allocator();
    for (0..200_000) |_| _ = try hiddenGarbage(a, 200);
    try testing.expect(heap.stats.collections > 0);
    try testing.expect(heap.stats.peak_bytes < 3 * min_threshold);
}
