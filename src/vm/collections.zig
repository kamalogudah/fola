//! Generic data structures behind Fola's advanced collection classes.
//!
//! - `BinaryHeap`: an array-backed binary heap (`Heap`, `MinHeap`,
//!   `MaxHeap`, `PriorityQueue`) with O(log n) `push`/`pop` and O(1) `peek`.
//! - `SortedList`: a sorted array with binary search (`SortedSet`,
//!   `SortedMap`) — O(log n) lookups and O(n) inserts/removes.
//! - `LruCache`: a hash map onto an intrusive doubly linked list
//!   (`LRUCache`), so `get`, `put`, and eviction are all O(1).
//! - `Trie`: a byte-wise prefix tree (`Trie`) whose edges are kept sorted,
//!   so enumerating keys yields them in lexicographic order. Each node
//!   counts the keys below it, making `countPrefix` O(prefix length).
//!
//! Nothing here knows about `Value`: element types are generic, and ordering
//! comes from a caller-supplied context so `eval.zig` can order elements
//! with a Ruby block (whose errors propagate through these functions). A
//! heap context has `fn before(ctx, a: T, b: T) !bool` (whether `a` comes
//! out first); a sorted-list context has `fn order(ctx, a: T, b: T)
//! !std.math.Order`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// An array-backed binary heap of `T`. Ordering comes from the context passed
/// to `push`/`pop` (`fn before(ctx, a, b) !bool`), which must be the same
/// for every call on one heap.
pub fn BinaryHeap(comptime T: type) type {
    return struct {
        const Self = @This();

        items: std.ArrayListUnmanaged(T) = .empty,

        /// Free the heap's storage.
        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.items.deinit(gpa);
        }

        /// The number of elements.
        pub fn len(self: *const Self) usize {
            return self.items.items.len;
        }

        /// The element `pop` would return, without removing it.
        pub fn peek(self: *const Self) ?T {
            return if (self.items.items.len == 0) null else self.items.items[0];
        }

        /// Add `item`, O(log n).
        pub fn push(self: *Self, gpa: Allocator, item: T, ctx: anytype) !void {
            try self.items.append(gpa, item);
            try self.siftUp(self.items.items.len - 1, ctx);
        }

        /// Remove and return the first element by the context's order, or null
        /// when empty. O(log n).
        pub fn pop(self: *Self, ctx: anytype) !?T {
            const items = self.items.items;
            if (items.len == 0) return null;
            const top = items[0];
            items[0] = items[items.len - 1];
            self.items.items.len -= 1;
            if (self.items.items.len > 1) try self.siftDown(0, ctx);
            return top;
        }

        /// Remove every element, keeping the allocated capacity.
        pub fn clear(self: *Self) void {
            self.items.clearRetainingCapacity();
        }

        /// Every element in the order repeated `pop`s would return them,
        /// leaving the heap untouched. Caller owns the returned slice.
        pub fn sorted(self: *const Self, gpa: Allocator, ctx: anytype) ![]T {
            var copy: Self = .{ .items = try self.items.clone(gpa) };
            defer copy.deinit(gpa);
            const out = try gpa.alloc(T, copy.len());
            errdefer gpa.free(out);
            for (out) |*slot| slot.* = (try copy.pop(ctx)).?;
            return out;
        }

        fn siftUp(self: *Self, start: usize, ctx: anytype) !void {
            const items = self.items.items;
            var i = start;
            while (i > 0) {
                const parent = (i - 1) / 2;
                if (!try ctx.before(items[i], items[parent])) break;
                std.mem.swap(T, &items[i], &items[parent]);
                i = parent;
            }
        }

        fn siftDown(self: *Self, start: usize, ctx: anytype) !void {
            const items = self.items.items;
            var i = start;
            while (true) {
                var best = i;
                const left = 2 * i + 1;
                const right = left + 1;
                if (left < items.len and try ctx.before(items[left], items[best])) best = left;
                if (right < items.len and try ctx.before(items[right], items[best])) best = right;
                if (best == i) return;
                std.mem.swap(T, &items[i], &items[best]);
                i = best;
            }
        }
    };
}

/// A sorted array of `T` without duplicates, ordered by the context passed to
/// each call (`fn order(ctx, a, b) !std.math.Order`), which must be the same
/// for every call on one list.
pub fn SortedList(comptime T: type) type {
    return struct {
        const Self = @This();

        items: std.ArrayListUnmanaged(T) = .empty,

        /// Where a probe belongs: the insertion index, and whether an equal element
        /// is already there.
        pub const Position = struct { index: usize, found: bool };

        /// Free the list's storage.
        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.items.deinit(gpa);
        }

        /// The number of elements.
        pub fn len(self: *const Self) usize {
            return self.items.items.len;
        }

        /// The index of the first element not ordered before `probe`, and
        /// whether that element equals it.
        pub fn find(self: *const Self, probe: T, ctx: anytype) !Position {
            var lo: usize = 0;
            var hi: usize = self.items.items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (try ctx.order(self.items.items[mid], probe) == .lt) lo = mid + 1 else hi = mid;
            }
            const found = lo < self.items.items.len and try ctx.order(self.items.items[lo], probe) == .eq;
            return .{ .index = lo, .found = found };
        }

        /// A pointer to the element equal to `probe`, or null. O(log n).
        pub fn get(self: *const Self, probe: T, ctx: anytype) !?*T {
            const pos = try self.find(probe, ctx);
            return if (pos.found) &self.items.items[pos.index] else null;
        }

        /// Insert `item`, or overwrite the equal element already present.
        /// Returns the element it replaced.
        pub fn put(self: *Self, gpa: Allocator, item: T, ctx: anytype) !?T {
            const pos = try self.find(item, ctx);
            if (pos.found) {
                const old = self.items.items[pos.index];
                self.items.items[pos.index] = item;
                return old;
            }
            try self.items.insert(gpa, pos.index, item);
            return null;
        }

        /// Insert `item` unless an equal element is present. Returns whether
        /// it was inserted.
        pub fn add(self: *Self, gpa: Allocator, item: T, ctx: anytype) !bool {
            const pos = try self.find(item, ctx);
            if (pos.found) return false;
            try self.items.insert(gpa, pos.index, item);
            return true;
        }

        /// Remove and return the element equal to `probe`, or null. O(n).
        pub fn remove(self: *Self, probe: T, ctx: anytype) !?T {
            const pos = try self.find(probe, ctx);
            if (!pos.found) return null;
            return self.items.orderedRemove(pos.index);
        }

        /// The greatest element not ordered after `probe`.
        pub fn floor(self: *const Self, probe: T, ctx: anytype) !?T {
            const pos = try self.find(probe, ctx);
            if (pos.found) return self.items.items[pos.index];
            return if (pos.index == 0) null else self.items.items[pos.index - 1];
        }

        /// The least element not ordered before `probe`.
        pub fn ceil(self: *const Self, probe: T, ctx: anytype) !?T {
            const pos = try self.find(probe, ctx);
            return if (pos.index < self.items.items.len) self.items.items[pos.index] else null;
        }

        /// The elements from `lo` to `hi`, inclusive.
        pub fn range(self: *const Self, lo: T, hi: T, ctx: anytype) ![]const T {
            const start = (try self.find(lo, ctx)).index;
            const upper = try self.find(hi, ctx);
            const end = if (upper.found) upper.index + 1 else upper.index;
            return self.items.items[start..@max(start, end)];
        }

        /// Remove every element, keeping the allocated capacity.
        pub fn clear(self: *Self) void {
            self.items.clearRetainingCapacity();
        }
    };
}

/// A fixed-capacity cache keyed by byte strings that evicts the least
/// recently used entry. Keys are copied in; `V` is stored by value.
pub fn LruCache(comptime V: type) type {
    return struct {
        const Self = @This();
        const none = std.math.maxInt(u32);

        capacity: usize,
        map: std.StringHashMapUnmanaged(u32) = .empty,
        nodes: std.ArrayListUnmanaged(Node) = .empty,
        free: std.ArrayListUnmanaged(u32) = .empty,
        /// Most recently used.
        head: u32 = none,
        /// Least recently used; evicted first.
        tail: u32 = none,

        const Node = struct { key: []const u8, value: V, prev: u32, next: u32 };

        /// An empty cache holding at most `capacity` entries (a capacity of 0
        /// stores nothing).
        pub fn init(capacity: usize) Self {
            return .{ .capacity = capacity };
        }

        /// Free every key and the cache's storage.
        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.clear(gpa);
            self.map.deinit(gpa);
            self.nodes.deinit(gpa);
            self.free.deinit(gpa);
        }

        /// The number of entries.
        pub fn len(self: *const Self) usize {
            return self.map.count();
        }

        /// The value for `key`, marking it most recently used.
        pub fn get(self: *Self, key: []const u8) ?*V {
            const index = self.map.get(key) orelse return null;
            self.unlink(index);
            self.linkFront(index);
            return &self.nodes.items[index].value;
        }

        /// The value for `key`, leaving the usage order alone.
        pub fn peek(self: *const Self, key: []const u8) ?*V {
            const index = self.map.get(key) orelse return null;
            return &self.nodes.items[index].value;
        }

        /// Store `value` under `key` as the most recently used entry,
        /// evicting the least recently used one when over capacity. Returns
        /// the evicted value, if any.
        pub fn put(self: *Self, gpa: Allocator, key: []const u8, value: V) !?V {
            if (self.map.get(key)) |index| {
                self.nodes.items[index].value = value;
                self.unlink(index);
                self.linkFront(index);
                return null;
            }
            if (self.capacity == 0) return value;
            try self.map.ensureUnusedCapacity(gpa, 1);
            try self.nodes.ensureUnusedCapacity(gpa, 1);
            const owned = try gpa.dupe(u8, key);
            const index: u32 = if (self.free.pop()) |slot| slot else blk: {
                self.nodes.appendAssumeCapacity(undefined);
                break :blk @intCast(self.nodes.items.len - 1);
            };
            self.nodes.items[index] = .{ .key = owned, .value = value, .prev = none, .next = none };
            self.map.putAssumeCapacity(owned, index);
            self.linkFront(index);
            if (self.map.count() > self.capacity) return self.evict(gpa);
            return null;
        }

        /// Remove `key`, returning its value, or null when absent.
        pub fn remove(self: *Self, gpa: Allocator, key: []const u8) ?V {
            const index = self.map.get(key) orelse return null;
            const value = self.nodes.items[index].value;
            self.release(gpa, index);
            return value;
        }

        /// Change the capacity, evicting least recently used entries that no
        /// longer fit.
        pub fn resize(self: *Self, gpa: Allocator, capacity: usize) void {
            self.capacity = capacity;
            while (self.map.count() > capacity) _ = self.evict(gpa);
        }

        /// Remove every entry, freeing the keys and keeping the capacity.
        pub fn clear(self: *Self, gpa: Allocator) void {
            var index = self.head;
            while (index != none) {
                const next = self.nodes.items[index].next;
                gpa.free(self.nodes.items[index].key);
                index = next;
            }
            self.map.clearRetainingCapacity();
            self.nodes.clearRetainingCapacity();
            self.free.clearRetainingCapacity();
            self.head = none;
            self.tail = none;
        }

        /// Walks entries from most to least recently used.
        pub const Iterator = struct {
            cache: *const Self,
            index: u32,

            /// The next entry, or null after the least recently used one. The key
            /// borrows the cache's copy.
            pub fn next(it: *Iterator) ?struct { key: []const u8, value: V } {
                if (it.index == none) return null;
                const node = it.cache.nodes.items[it.index];
                it.index = node.next;
                return .{ .key = node.key, .value = node.value };
            }
        };

        /// Iterate from most to least recently used, without changing the order.
        pub fn iterator(self: *const Self) Iterator {
            return .{ .cache = self, .index = self.head };
        }

        fn evict(self: *Self, gpa: Allocator) ?V {
            if (self.tail == none) return null;
            const value = self.nodes.items[self.tail].value;
            self.release(gpa, self.tail);
            return value;
        }

        fn release(self: *Self, gpa: Allocator, index: u32) void {
            const key = self.nodes.items[index].key;
            _ = self.map.remove(key);
            gpa.free(key);
            self.unlink(index);
            // `remove` reserved no room up front, so a failed append just
            // leaves the slot unused rather than reused.
            self.free.append(gpa, index) catch {};
        }

        fn unlink(self: *Self, index: u32) void {
            const node = &self.nodes.items[index];
            if (node.prev != none) self.nodes.items[node.prev].next = node.next else self.head = node.next;
            if (node.next != none) self.nodes.items[node.next].prev = node.prev else self.tail = node.prev;
            node.prev = none;
            node.next = none;
        }

        fn linkFront(self: *Self, index: u32) void {
            const node = &self.nodes.items[index];
            node.prev = none;
            node.next = self.head;
            if (self.head != none) self.nodes.items[self.head].prev = index;
            self.head = index;
            if (self.tail == none) self.tail = index;
        }
    };
}

/// A prefix tree over byte-string keys, each mapped to a `V`.
pub fn Trie(comptime V: type) type {
    return struct {
        const Self = @This();
        const root = 0;

        /// `nodes[0]` is the root; created by the first `put`.
        nodes: std.ArrayListUnmanaged(Node) = .empty,
        free: std.ArrayListUnmanaged(u32) = .empty,

        const Edge = struct { byte: u8, child: u32 };
        const Node = struct {
            value: ?V = null,
            /// Sorted by `byte`.
            edges: std.ArrayListUnmanaged(Edge) = .empty,
            /// Keys stored at or below this node.
            count: usize = 0,
        };

        /// A key and its value, as `collect` returns them.
        pub const Entry = struct { key: []u8, value: V };

        /// Free every node.
        pub fn deinit(self: *Self, gpa: Allocator) void {
            for (self.nodes.items) |*node| node.edges.deinit(gpa);
            self.nodes.deinit(gpa);
            self.free.deinit(gpa);
        }

        /// The number of keys.
        pub fn len(self: *const Self) usize {
            return if (self.nodes.items.len == 0) 0 else self.nodes.items[root].count;
        }

        /// Store `value` under `key`, returning the value it replaced.
        pub fn put(self: *Self, gpa: Allocator, key: []const u8, value: V) !?V {
            if (self.nodes.items.len == 0) try self.nodes.append(gpa, .{});
            // Walk (and grow) the path first, so a failed allocation leaves
            // every count as it was.
            var index: u32 = root;
            for (key) |byte| index = try self.childOrCreate(gpa, index, byte);
            const old = self.nodes.items[index].value;
            self.nodes.items[index].value = value;
            if (old == null) {
                index = root;
                self.nodes.items[root].count += 1;
                for (key) |byte| {
                    index = self.child(index, byte).?;
                    self.nodes.items[index].count += 1;
                }
            }
            return old;
        }

        /// The value stored under exactly `key`, or null.
        pub fn get(self: *const Self, key: []const u8) ?V {
            const index = self.walk(key) orelse return null;
            return self.nodes.items[index].value;
        }

        /// Whether any key starts with `prefix`.
        pub fn hasPrefix(self: *const Self, prefix: []const u8) bool {
            return self.countPrefix(prefix) > 0;
        }

        /// How many keys start with `prefix` (all keys for an empty prefix).
        /// O(prefix length).
        pub fn countPrefix(self: *const Self, prefix: []const u8) usize {
            const index = self.walk(prefix) orelse return 0;
            return self.nodes.items[index].count;
        }

        /// The length of the longest key that `text` starts with.
        pub fn longestPrefix(self: *const Self, text: []const u8) ?usize {
            if (self.nodes.items.len == 0) return null;
            var best: ?usize = if (self.nodes.items[root].value != null) 0 else null;
            var index: u32 = root;
            for (text, 1..) |byte, depth| {
                index = self.child(index, byte) orelse break;
                if (self.nodes.items[index].value != null) best = depth;
            }
            return best;
        }

        /// Remove `key`, returning its value, or null when absent. Nodes left
        /// without keys are recycled.
        pub fn remove(self: *Self, gpa: Allocator, key: []const u8) ?V {
            const index = self.walk(key) orelse return null;
            const old = self.nodes.items[index].value orelse return null;
            self.nodes.items[index].value = null;
            self.nodes.items[root].count -= 1;
            // Decrement along the path, noting the first node left empty.
            var parent: u32 = root;
            var cut: ?struct { parent: u32, depth: usize } = null;
            for (key, 0..) |byte, depth| {
                const next = self.child(parent, byte).?;
                self.nodes.items[next].count -= 1;
                if (cut == null and self.nodes.items[next].count == 0) cut = .{ .parent = parent, .depth = depth };
                parent = next;
            }
            // Cut that node from its parent, then recycle it and everything
            // below it on the path (nothing else lives below an empty node).
            const at = cut orelse return old;
            var node: ?u32 = self.child(at.parent, key[at.depth]).?;
            _ = self.nodes.items[at.parent].edges.orderedRemove(self.edgeIndex(at.parent, key[at.depth]).index);
            for (key[at.depth + 1 ..]) |byte| {
                const next = self.child(node.?, byte);
                self.recycle(gpa, node.?);
                node = next;
            }
            if (node) |last| self.recycle(gpa, last);
            return old;
        }

        /// Every key starting with `prefix`, in lexicographic order. Caller
        /// owns the slice and each entry's key.
        pub fn collect(self: *const Self, gpa: Allocator, prefix: []const u8) ![]Entry {
            var out: std.ArrayListUnmanaged(Entry) = .empty;
            errdefer {
                for (out.items) |entry| gpa.free(entry.key);
                out.deinit(gpa);
            }
            const start = self.walk(prefix) orelse return out.toOwnedSlice(gpa);
            var key: std.ArrayListUnmanaged(u8) = .empty;
            defer key.deinit(gpa);
            try key.appendSlice(gpa, prefix);
            try self.collectFrom(gpa, start, &key, &out);
            return out.toOwnedSlice(gpa);
        }

        /// Remove every key.
        pub fn clear(self: *Self, gpa: Allocator) void {
            for (self.nodes.items) |*node| node.edges.deinit(gpa);
            self.nodes.clearRetainingCapacity();
            self.free.clearRetainingCapacity();
        }

        fn collectFrom(self: *const Self, gpa: Allocator, index: u32, key: *std.ArrayListUnmanaged(u8), out: *std.ArrayListUnmanaged(Entry)) !void {
            const node = self.nodes.items[index];
            if (node.value) |value| {
                const owned = try gpa.dupe(u8, key.items);
                out.append(gpa, .{ .key = owned, .value = value }) catch |err| {
                    gpa.free(owned);
                    return err;
                };
            }
            for (node.edges.items) |edge| {
                try key.append(gpa, edge.byte);
                try self.collectFrom(gpa, edge.child, key, out);
                key.items.len -= 1;
            }
        }

        fn walk(self: *const Self, key: []const u8) ?u32 {
            if (self.nodes.items.len == 0) return null;
            var index: u32 = root;
            for (key) |byte| index = self.child(index, byte) orelse return null;
            return index;
        }

        fn edgeIndex(self: *const Self, index: u32, byte: u8) struct { index: usize, found: bool } {
            const edges = self.nodes.items[index].edges.items;
            var lo: usize = 0;
            var hi: usize = edges.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (edges[mid].byte < byte) lo = mid + 1 else hi = mid;
            }
            return .{ .index = lo, .found = lo < edges.len and edges[lo].byte == byte };
        }

        fn child(self: *const Self, index: u32, byte: u8) ?u32 {
            const pos = self.edgeIndex(index, byte);
            return if (pos.found) self.nodes.items[index].edges.items[pos.index].child else null;
        }

        fn childOrCreate(self: *Self, gpa: Allocator, index: u32, byte: u8) !u32 {
            const pos = self.edgeIndex(index, byte);
            if (pos.found) return self.nodes.items[index].edges.items[pos.index].child;
            try self.nodes.items[index].edges.ensureUnusedCapacity(gpa, 1);
            const fresh: u32 = if (self.free.pop()) |slot| slot else blk: {
                try self.nodes.append(gpa, .{});
                break :blk @intCast(self.nodes.items.len - 1);
            };
            self.nodes.items[fresh] = .{};
            self.nodes.items[index].edges.insertAssumeCapacity(pos.index, .{ .byte = byte, .child = fresh });
            return fresh;
        }

        fn recycle(self: *Self, gpa: Allocator, index: u32) void {
            const node = &self.nodes.items[index];
            node.edges.deinit(gpa);
            node.* = .{};
            self.free.append(gpa, index) catch {};
        }
    };
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

const IntMin = struct {
    pub fn before(_: IntMin, a: i64, b: i64) !bool {
        return a < b;
    }
    pub fn order(_: IntMin, a: i64, b: i64) !std.math.Order {
        return std.math.order(a, b);
    }
};

const IntMax = struct {
    pub fn before(_: IntMax, a: i64, b: i64) !bool {
        return a > b;
    }
};

test "BinaryHeap: pops in order and peeks the top" {
    var heap: BinaryHeap(i64) = .{};
    defer heap.deinit(testing.allocator);
    for ([_]i64{ 5, 3, 8, 1, 9, 2, 7 }) |n| try heap.push(testing.allocator, n, IntMin{});
    try testing.expectEqual(@as(?i64, 1), heap.peek());
    const sorted = try heap.sorted(testing.allocator, IntMin{});
    defer testing.allocator.free(sorted);
    try testing.expectEqualSlices(i64, &.{ 1, 2, 3, 5, 7, 8, 9 }, sorted);
    try testing.expectEqual(@as(usize, 7), heap.len());
    var popped: [7]i64 = undefined;
    for (&popped) |*slot| slot.* = (try heap.pop(IntMin{})).?;
    try testing.expectEqualSlices(i64, &.{ 1, 2, 3, 5, 7, 8, 9 }, &popped);
    try testing.expectEqual(@as(?i64, null), try heap.pop(IntMin{}));
}

test "BinaryHeap: max ordering and a context error propagates" {
    var heap: BinaryHeap(i64) = .{};
    defer heap.deinit(testing.allocator);
    for ([_]i64{ 4, 10, 6 }) |n| try heap.push(testing.allocator, n, IntMax{});
    try testing.expectEqual(@as(?i64, 10), try heap.pop(IntMax{}));
    try testing.expectEqual(@as(?i64, 6), try heap.pop(IntMax{}));

    const Failing = struct {
        pub fn before(_: @This(), _: i64, _: i64) error{Boom}!bool {
            return error.Boom;
        }
    };
    try testing.expectError(error.Boom, heap.push(testing.allocator, 1, Failing{}));
}

test "BinaryHeap: heapsorts 100k pseudo-random values" {
    var heap: BinaryHeap(i64) = .{};
    defer heap.deinit(testing.allocator);
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    for (0..100_000) |_| try heap.push(testing.allocator, random.int(i32), IntMin{});
    var last: i64 = std.math.minInt(i64);
    while (try heap.pop(IntMin{})) |n| {
        try testing.expect(n >= last);
        last = n;
    }
}

test "SortedList: keeps order, dedupes, and answers floor/ceil/range" {
    var list: SortedList(i64) = .{};
    defer list.deinit(testing.allocator);
    for ([_]i64{ 30, 10, 20, 10, 50 }) |n| _ = try list.add(testing.allocator, n, IntMin{});
    try testing.expectEqualSlices(i64, &.{ 10, 20, 30, 50 }, list.items.items);
    try testing.expect(!try list.add(testing.allocator, 20, IntMin{}));
    try testing.expectEqual(@as(?i64, 30), try list.floor(40, IntMin{}));
    try testing.expectEqual(@as(?i64, 30), try list.floor(30, IntMin{}));
    try testing.expectEqual(@as(?i64, null), try list.floor(5, IntMin{}));
    try testing.expectEqual(@as(?i64, 50), try list.ceil(31, IntMin{}));
    try testing.expectEqual(@as(?i64, null), try list.ceil(51, IntMin{}));
    try testing.expectEqualSlices(i64, &.{ 20, 30 }, try list.range(15, 30, IntMin{}));
    try testing.expectEqualSlices(i64, &.{}, try list.range(31, 40, IntMin{}));
    try testing.expectEqual(@as(?i64, 20), try list.remove(20, IntMin{}));
    try testing.expectEqual(@as(?i64, null), try list.remove(20, IntMin{}));
    try testing.expectEqualSlices(i64, &.{ 10, 30, 50 }, list.items.items);
}

test "SortedList: put replaces an equal element" {
    const Pair = struct { key: i64, val: u8 };
    const ByKey = struct {
        pub fn order(_: @This(), a: Pair, b: Pair) !std.math.Order {
            return std.math.order(a.key, b.key);
        }
    };
    var list: SortedList(Pair) = .{};
    defer list.deinit(testing.allocator);
    try testing.expectEqual(@as(?Pair, null), try list.put(testing.allocator, .{ .key = 2, .val = 'a' }, ByKey{}));
    _ = try list.put(testing.allocator, .{ .key = 1, .val = 'b' }, ByKey{});
    const old = try list.put(testing.allocator, .{ .key = 2, .val = 'c' }, ByKey{});
    try testing.expectEqual(@as(u8, 'a'), old.?.val);
    try testing.expectEqual(@as(u8, 'c'), (try list.get(.{ .key = 2, .val = 0 }, ByKey{})).?.val);
    try testing.expectEqual(@as(usize, 2), list.len());
}

test "LruCache: evicts the least recently used entry" {
    var cache = LruCache(i64).init(2);
    defer cache.deinit(testing.allocator);
    try testing.expectEqual(@as(?i64, null), try cache.put(testing.allocator, "a", 1));
    try testing.expectEqual(@as(?i64, null), try cache.put(testing.allocator, "b", 2));
    try testing.expectEqual(@as(i64, 1), cache.get("a").?.*);
    // "b" is now the least recently used.
    try testing.expectEqual(@as(?i64, 2), try cache.put(testing.allocator, "c", 3));
    try testing.expect(cache.peek("b") == null);
    var it = cache.iterator();
    try testing.expectEqualStrings("c", it.next().?.key);
    try testing.expectEqualStrings("a", it.next().?.key);
    try testing.expect(it.next() == null);
    // `peek` doesn't promote, so "a" is evicted next.
    _ = cache.peek("a");
    try testing.expectEqual(@as(?i64, 1), try cache.put(testing.allocator, "d", 4));
}

test "LruCache: update, remove, resize, and clear" {
    var cache = LruCache(i64).init(3);
    defer cache.deinit(testing.allocator);
    _ = try cache.put(testing.allocator, "a", 1);
    _ = try cache.put(testing.allocator, "b", 2);
    _ = try cache.put(testing.allocator, "c", 3);
    _ = try cache.put(testing.allocator, "a", 10);
    try testing.expectEqual(@as(usize, 3), cache.len());
    try testing.expectEqual(@as(?i64, 2), cache.remove(testing.allocator, "b"));
    try testing.expectEqual(@as(?i64, null), cache.remove(testing.allocator, "b"));
    _ = try cache.put(testing.allocator, "d", 4);
    cache.resize(testing.allocator, 1);
    try testing.expectEqual(@as(usize, 1), cache.len());
    try testing.expectEqual(@as(i64, 4), cache.peek("d").?.*);
    cache.clear(testing.allocator);
    try testing.expectEqual(@as(usize, 0), cache.len());
    _ = try cache.put(testing.allocator, "e", 5);
    try testing.expectEqual(@as(i64, 5), cache.get("e").?.*);
}

test "LruCache: 200k operations reuse a bounded node pool" {
    var cache = LruCache(usize).init(1000);
    defer cache.deinit(testing.allocator);
    var key_buf: [32]u8 = undefined;
    for (0..200_000) |i| {
        const key = try std.fmt.bufPrint(&key_buf, "k{d}", .{i});
        _ = try cache.put(testing.allocator, key, i);
        if (i % 3 == 0) _ = cache.get(key);
    }
    try testing.expectEqual(@as(usize, 1000), cache.len());
    try testing.expect(cache.nodes.items.len <= 1001);
    try testing.expectEqual(@as(usize, 199_999), cache.peek("k199999").?.*);
    try testing.expect(cache.peek("k0") == null);
}

test "Trie: lookups, prefixes, and lexicographic collection" {
    var trie: Trie(u32) = .{};
    defer trie.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), trie.len());
    try testing.expect(trie.get("") == null);
    for ([_][]const u8{ "car", "cart", "care", "cat", "dog" }, 0..) |word, i| {
        try testing.expectEqual(@as(?u32, null), try trie.put(testing.allocator, word, @intCast(i)));
    }
    try testing.expectEqual(@as(?u32, 0), try trie.put(testing.allocator, "car", 9));
    try testing.expectEqual(@as(usize, 5), trie.len());
    try testing.expectEqual(@as(?u32, 9), trie.get("car"));
    try testing.expect(trie.get("ca") == null);
    try testing.expect(trie.hasPrefix("ca"));
    try testing.expect(!trie.hasPrefix("cow"));
    try testing.expectEqual(@as(usize, 4), trie.countPrefix("ca"));
    try testing.expectEqual(@as(?usize, 4), trie.longestPrefix("cartoon"));
    try testing.expectEqual(@as(?usize, null), trie.longestPrefix("ca"));

    const entries = try trie.collect(testing.allocator, "car");
    defer {
        for (entries) |entry| testing.allocator.free(entry.key);
        testing.allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expectEqualStrings("car", entries[0].key);
    try testing.expectEqualStrings("care", entries[1].key);
    try testing.expectEqualStrings("cart", entries[2].key);
}

test "Trie: remove prunes empty branches and recycles nodes" {
    var trie: Trie(bool) = .{};
    defer trie.deinit(testing.allocator);
    _ = try trie.put(testing.allocator, "tea", true);
    _ = try trie.put(testing.allocator, "team", true);
    const node_count = trie.nodes.items.len;
    try testing.expectEqual(@as(?bool, null), trie.remove(testing.allocator, "te"));
    try testing.expectEqual(@as(?bool, true), trie.remove(testing.allocator, "team"));
    try testing.expect(!trie.hasPrefix("team"));
    try testing.expect(trie.get("tea").?);
    try testing.expectEqual(@as(usize, 1), trie.len());
    _ = try trie.put(testing.allocator, "tear", true);
    try testing.expectEqual(node_count, trie.nodes.items.len);
    try testing.expectEqual(@as(?bool, true), trie.remove(testing.allocator, "tea"));
    try testing.expectEqual(@as(?bool, true), trie.remove(testing.allocator, "tear"));
    try testing.expectEqual(@as(usize, 0), trie.len());
    try testing.expect(!trie.hasPrefix("t"));
}

test "Trie: the empty key and clear" {
    var trie: Trie(u8) = .{};
    defer trie.deinit(testing.allocator);
    _ = try trie.put(testing.allocator, "", 1);
    _ = try trie.put(testing.allocator, "a", 2);
    try testing.expectEqual(@as(?u8, 1), trie.get(""));
    try testing.expectEqual(@as(?usize, 0), trie.longestPrefix("b"));
    try testing.expectEqual(@as(?u8, 1), trie.remove(testing.allocator, ""));
    try testing.expectEqual(@as(usize, 1), trie.len());
    trie.clear(testing.allocator);
    try testing.expectEqual(@as(usize, 0), trie.len());
    try testing.expect(trie.get("a") == null);
}
