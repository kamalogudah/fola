//! Runtime string interning and a symbol table built on top of it.
//!
//! `ConstantPool` (see `constant_pool.zig`) already dedupes string/symbol
//! *literals* at compile time, one pool per `Chunk`. `Interner` does the
//! same job for strings produced at runtime (e.g. concatenation, `upcase`,
//! `gsub` — see `value.zig`'s `Value.add` and `string.zig`), and for
//! literals seen across more than one `Chunk`, at the `VM`'s lifetime
//! instead of a single chunk's: `intern` returns the *existing* owned copy
//! for a string it's already seen, so identical runtime strings end up as
//! the same `[]const u8` slice (same pointer, same backing bytes) instead
//! of each allocating their own — deduplicating memory, and enabling
//! pointer-equality shortcuts for callers willing to route through it.
//!
//! `SymbolTable` layers a name→`u32` id assignment on top of an `Interner`:
//! once a symbol's name has been interned, `idFor` hands back a small
//! integer instead of the string itself, so repeated symbol comparisons
//! (e.g. dispatching on a method name) can compare two `u32`s instead of
//! doing a byte-by-byte string comparison every time.

const std = @import("std");

/// Interning can only fail to allocate.
pub const Error = error{OutOfMemory};

/// Deduplicates byte strings: `intern`ing an already-seen string returns
/// the same slice every previous caller got back, instead of allocating a
/// new copy. Owns every unique string it has seen; `deinit` frees them all.
pub const Interner = struct {
    /// Set of interned strings — the map's keys are the owned copies;
    /// values are unused (`StringHashMapUnmanaged` used as a string set).
    table: std.StringHashMapUnmanaged(void) = .empty,
    /// Total bytes owned by unique entries currently interned (profiling
    /// hook — see module doc comment and `constant_pool.zig`'s literal
    /// interning for the compile-time counterpart of this dedup).
    bytes: usize = 0,
    /// Times `intern` was called with a string already present (a
    /// dedup hit — no allocation happened).
    hits: usize = 0,
    /// Times `intern` had to allocate a new copy (a miss — first time
    /// this string's bytes were seen).
    misses: usize = 0,

    /// Free every interned string; slices handed out become invalid.
    pub fn deinit(self: *Interner, allocator: std.mem.Allocator) void {
        var it = self.table.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        self.table.deinit(allocator);
    }

    /// Number of distinct strings currently interned.
    pub fn count(self: *const Interner) usize {
        return self.table.count();
    }

    /// Return the canonical owned copy of `s`: if an equal string was
    /// interned before, its existing slice is returned (a hit, no
    /// allocation); otherwise `s` is copied, stored, and the new owned
    /// slice returned (a miss). Two calls with equal bytes always return
    /// the same slice (same pointer), so callers can compare interned
    /// strings with `==` on the slice pointer instead of `std.mem.eql`.
    pub fn intern(self: *Interner, allocator: std.mem.Allocator, s: []const u8) Error![]const u8 {
        return self.internIn(allocator, allocator, s);
    }

    /// `intern`, keeping the table in `table_allocator` and copying new
    /// strings into `string_allocator`. The VM puts the copies on its
    /// collected heap and the table outside it, so the table doesn't keep
    /// them alive: it's a weak set, emptied of collected strings by
    /// `prune`. (The table never frees its strings then; don't call
    /// `deinit` on such an interner, call `deinitTable`.)
    pub fn internIn(self: *Interner, table_allocator: std.mem.Allocator, string_allocator: std.mem.Allocator, s: []const u8) Error![]const u8 {
        // Reserve the table slot first, so a collection the copy triggers
        // happens before the new key is stored.
        self.table.ensureUnusedCapacity(table_allocator, 1) catch return error.OutOfMemory;
        if (self.table.getKey(s)) |existing| {
            self.hits += 1;
            return existing;
        }
        const owned = string_allocator.dupe(u8, s) catch return error.OutOfMemory;
        self.table.putAssumeCapacityNoClobber(owned, {});
        self.bytes += owned.len;
        self.misses += 1;
        return owned;
    }

    /// Drop every string `isLive` says is gone, without freeing it (its
    /// allocator already has). For a weak interner (see `internIn`), after
    /// each collection.
    pub fn prune(self: *Interner, context: anytype, comptime isLive: fn (@TypeOf(context), []const u8) bool) void {
        var removed = false;
        var it = self.table.keyIterator();
        while (it.next()) |key| {
            if (isLive(context, key.*)) continue;
            self.bytes -= key.len;
            self.table.removeByPtr(key);
            removed = true;
        }
        // Removing leaves tombstones that every later lookup has to probe
        // past; with strings dropped on every collection they would fill
        // the table. Rehashing in place clears them without allocating.
        if (removed) self.table.rehash(std.hash_map.StringContext{});
    }

    /// Free the table but not the strings in it (see `internIn`).
    pub fn deinitTable(self: *Interner, table_allocator: std.mem.Allocator) void {
        self.table.deinit(table_allocator);
    }
};

/// A name→id assignment layered on an `Interner`: every distinct symbol
/// name interned gets one stable `u32`, assigned in first-seen order, so
/// two symbols with the same name always resolve to the same id and can be
/// compared as integers instead of strings thereafter.
pub const SymbolTable = struct {
    interner: Interner = .{},
    /// Interned name → its id.
    ids: std.StringHashMapUnmanaged(u32) = .empty,
    /// id → its interned name (index is the id).
    names: std.ArrayListUnmanaged([]const u8) = .empty,

    /// Free the table and its interner.
    pub fn deinit(self: *SymbolTable, allocator: std.mem.Allocator) void {
        // `names`' entries are the same slices owned by `interner` (see
        // `idFor`), so only the list spine is freed here.
        self.names.deinit(allocator);
        self.ids.deinit(allocator);
        self.interner.deinit(allocator);
    }

    /// Number of distinct symbol names registered.
    pub fn count(self: *const SymbolTable) usize {
        return self.names.items.len;
    }

    /// Assign (or look up) the id for symbol name `s`. Interns `s` first
    /// so repeated names never allocate more than once, then reuses that
    /// canonical slice as both the `ids` key and the `names` entry.
    pub fn idFor(self: *SymbolTable, allocator: std.mem.Allocator, s: []const u8) Error!u32 {
        const canonical = try self.interner.intern(allocator, s);
        if (self.ids.get(canonical)) |id| return id;
        const id: u32 = @intCast(self.names.items.len);
        self.names.append(allocator, canonical) catch return error.OutOfMemory;
        self.ids.put(allocator, canonical, id) catch return error.OutOfMemory;
        return id;
    }

    /// The name registered for `id`. `id` must have come from `idFor` on
    /// this table.
    pub fn nameFor(self: *const SymbolTable, id: u32) []const u8 {
        return self.names.items[id];
    }
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "intern: identical strings share the same backing memory" {
    const gpa = testing.allocator;
    var interner: Interner = .{};
    defer interner.deinit(gpa);

    const a = try interner.intern(gpa, "hello");
    const b = try interner.intern(gpa, "hello");

    try testing.expectEqualStrings("hello", a);
    try testing.expectEqual(a.ptr, b.ptr);
    try testing.expectEqual(@as(usize, 1), interner.count());
}

test "intern: distinct strings get distinct backing memory" {
    const gpa = testing.allocator;
    var interner: Interner = .{};
    defer interner.deinit(gpa);

    const a = try interner.intern(gpa, "foo");
    const b = try interner.intern(gpa, "bar");

    try testing.expect(a.ptr != b.ptr);
    try testing.expectEqual(@as(usize, 2), interner.count());
}

test "intern: does not alias the caller's buffer" {
    const gpa = testing.allocator;
    var interner: Interner = .{};
    defer interner.deinit(gpa);

    var buf: [3]u8 = .{ 'f', 'o', 'o' };
    const interned = try interner.intern(gpa, &buf);
    buf[0] = 'x';

    try testing.expectEqualStrings("foo", interned);
}

test "intern: tracks hit/miss counts and total bytes accurately" {
    const gpa = testing.allocator;
    var interner: Interner = .{};
    defer interner.deinit(gpa);

    _ = try interner.intern(gpa, "hello"); // miss
    _ = try interner.intern(gpa, "hello"); // hit
    _ = try interner.intern(gpa, "hi"); // miss
    _ = try interner.intern(gpa, "hello"); // hit

    try testing.expectEqual(@as(usize, 2), interner.misses);
    try testing.expectEqual(@as(usize, 2), interner.hits);
    try testing.expectEqual(@as(usize, 7), interner.bytes); // "hello" + "hi"
}

test "SymbolTable: identical names resolve to the same id" {
    const gpa = testing.allocator;
    var symbols: SymbolTable = .{};
    defer symbols.deinit(gpa);

    const a = try symbols.idFor(gpa, "puts");
    const b = try symbols.idFor(gpa, "puts");

    try testing.expectEqual(a, b);
    try testing.expectEqual(@as(usize, 1), symbols.count());
}

test "SymbolTable: distinct names get distinct, stable ids" {
    const gpa = testing.allocator;
    var symbols: SymbolTable = .{};
    defer symbols.deinit(gpa);

    const puts_id = try symbols.idFor(gpa, "puts");
    const each_id = try symbols.idFor(gpa, "each");
    const puts_id_again = try symbols.idFor(gpa, "puts");

    try testing.expect(puts_id != each_id);
    try testing.expectEqual(puts_id, puts_id_again);
    try testing.expectEqualStrings("puts", symbols.nameFor(puts_id));
    try testing.expectEqualStrings("each", symbols.nameFor(each_id));
}

test "SymbolTable: ids are assigned in first-seen order starting at 0" {
    const gpa = testing.allocator;
    var symbols: SymbolTable = .{};
    defer symbols.deinit(gpa);

    try testing.expectEqual(@as(u32, 0), try symbols.idFor(gpa, "first"));
    try testing.expectEqual(@as(u32, 1), try symbols.idFor(gpa, "second"));
    try testing.expectEqual(@as(u32, 0), try symbols.idFor(gpa, "first"));
}

test "SymbolTable: sharing an Interner-backed name still dedupes memory" {
    const gpa = testing.allocator;
    var symbols: SymbolTable = .{};
    defer symbols.deinit(gpa);

    const a = try symbols.idFor(gpa, "each");
    _ = a;
    const b = try symbols.idFor(gpa, "each");
    _ = b;

    try testing.expectEqual(@as(usize, 1), symbols.interner.count());
    try testing.expectEqual(@as(usize, 1), symbols.interner.hits);
}

test "internIn/prune: a weak table forgets the strings prune reports dead" {
    var strings: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer strings.deinit();
    var interner: Interner = .{};
    defer interner.deinitTable(std.testing.allocator);

    const keep = try interner.internIn(std.testing.allocator, strings.allocator(), "keep");
    _ = try interner.internIn(std.testing.allocator, strings.allocator(), "drop");
    try std.testing.expectEqual(@as(usize, 2), interner.count());

    interner.prune(keep.ptr, struct {
        fn isLive(live: [*]const u8, s: []const u8) bool {
            return s.ptr == live;
        }
    }.isLive);
    try std.testing.expectEqual(@as(usize, 1), interner.count());
    try std.testing.expectEqual(keep.len, interner.bytes);
    try std.testing.expectEqual(keep.ptr, (try interner.internIn(std.testing.allocator, strings.allocator(), "keep")).ptr);
}
