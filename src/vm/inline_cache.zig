//! Polymorphic inline caches (PICs) for `call_method` dispatch.
//!
//! `execCallMethod` (see `vm.zig`) resolves a method by walking the
//! receiver's class, its included modules, and its superclass chain
//! (`findInstanceMethod`/`findSingletonMethod`) — real work every time,
//! even though a given call site (e.g. `obj.foo` at bytecode offset 42)
//! overwhelmingly sees the same receiver class call after call, especially
//! inside a loop. An `InlineCache` remembers, per call site, which
//! `*UserFunction` a receiver's `*Class` resolved to last time, so a repeat
//! visit from the same class can skip straight to that answer.
//!
//! Each call site is identified by its bytecode offset (`self.ip` at the
//! moment `execCallMethod` starts, captured before its operands are read) —
//! a stable, globally-unique key for the lifetime of a `Chunk`, since
//! `Chunk.code` is immutable once compiled and the VM never relocates it.
//! `VM.inline_caches` is a side table keyed by that offset; nothing in the
//! bytecode format itself changes.
//!
//! Each cache starts **uninitialized** (no entries). Seeing a receiver
//! class:
//!   - not yet in the cache is a **miss**: `execCallMethod` falls through to
//!     the full `findInstanceMethod`/`findSingletonMethod` walk, then
//!     records the `(class, method)` pair via `insert` — the cache becomes
//!     **monomorphic** after its first entry, **polymorphic** as a second
//!     and third distinct class are added (see `max_entries`).
//!   - already in the cache is a **hit**: `lookup` returns the cached
//!     `*UserFunction` directly, skipping the walk entirely.
//!   - arriving after `max_entries` distinct classes have already been
//!     cached **overflows** the cache: `insert` flips it **megamorphic**
//!     and stops adding new entries (the existing ones stay, and still
//!     serve hits — only *growing* the cache stops), since a call site
//!     that diverse is unlikely to have a small working set worth chasing
//!     further and only wastes the linear scan on lookups that were going
//!     to fall through to the full walk anyway.
//!
//! Cache entries are never invalidated: the bytecode compiler has no
//! opcode that mutates a `Class`'s method tables after it's built (no
//! `class_def`/`def`-inside-a-running-method support yet — see
//! `execCallMethod`'s doc comment), so a `(class, method)` pairing recorded
//! here can never go stale during a `VM.run()`. If the compiler ever grows
//! that ability, this cache will need a generation counter (bumped
//! whenever any `Class.methods`/`singleton_methods` table is mutated,
//! checked by `lookup`) to stay correct.

const std = @import("std");
const value = @import("value");

const Class = value.Class;
const UserFunction = value.UserFunction;

/// How many distinct `(class, method)` pairs a single call site's cache
/// holds before it gives up growing (see module doc comment).
pub const max_entries: usize = 4;

/// How full/uniform a single call site's cache is — purely observational
/// (see `VM.gc`-style `Stats` in `gc.zig` for the same profiling-hook
/// pattern): `uninitialized` has recorded nothing yet, `monomorphic` has
/// seen exactly one receiver class, `polymorphic` has seen 2..max_entries,
/// `megamorphic` overflowed past `max_entries` distinct classes.
pub const State = enum { uninitialized, monomorphic, polymorphic, megamorphic };

const Entry = struct {
    class: *Class,
    method: *UserFunction,
};

/// One call site's cache: up to `max_entries` `(class, method)` pairs,
/// linearly scanned (cheap at this size — no hashing needed to beat a
/// `StringHashMapUnmanaged` lookup plus a superclass/module walk).
pub const InlineCache = struct {
    entries: [max_entries]Entry = undefined,
    len: u8 = 0,
    /// Set once `len` would exceed `max_entries`; `insert` becomes a no-op
    /// from then on, but existing entries keep serving `lookup` hits.
    megamorphic: bool = false,
    /// Hit/miss counters — the allocation-profiling-style hook for this
    /// cache (see `gc.zig`'s `Stats`), so callers can measure real hit
    /// rates instead of guessing.
    hits: usize = 0,
    misses: usize = 0,

    /// Which `State` this cache is currently in.
    pub fn state(self: *const InlineCache) State {
        if (self.megamorphic) return .megamorphic;
        return switch (self.len) {
            0 => .uninitialized,
            1 => .monomorphic,
            else => .polymorphic,
        };
    }

    /// The fast path: return the cached method for `class_obj`, if any.
    /// `null` means a full resolve is needed (a genuine cache miss, or a
    /// call site with no cache yet).
    pub fn lookup(self: *InlineCache, class_obj: *Class) ?*UserFunction {
        for (self.entries[0..self.len]) |entry| {
            if (entry.class == class_obj) {
                self.hits += 1;
                return entry.method;
            }
        }
        self.misses += 1;
        return null;
    }

    /// Record that `class_obj` resolves to `method`, having just done the
    /// full lookup (the cache-miss path in `execCallMethod`). A no-op if
    /// `class_obj` is already cached (repeat miss due to `max_entries`
    /// overflow reordering isn't possible — see `state`) or if the cache
    /// has already gone megamorphic.
    pub fn insert(self: *InlineCache, class_obj: *Class, method: *UserFunction) void {
        if (self.megamorphic) return;
        for (self.entries[0..self.len]) |entry| {
            if (entry.class == class_obj) return;
        }
        if (self.len == max_entries) {
            self.megamorphic = true;
            return;
        }
        self.entries[self.len] = .{ .class = class_obj, .method = method };
        self.len += 1;
    }
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

fn testClass(name: []const u8) Class {
    return .{ .name = name };
}

fn testFunc(name: []const u8) UserFunction {
    return .{ .name = name, .params = &.{}, .body = undefined };
}

test "InlineCache: starts uninitialized and misses on first lookup" {
    var cache: InlineCache = .{};
    var class = testClass("Foo");

    try testing.expectEqual(State.uninitialized, cache.state());
    try testing.expectEqual(@as(?*UserFunction, null), cache.lookup(&class));
    try testing.expectEqual(@as(usize, 1), cache.misses);
    try testing.expectEqual(@as(usize, 0), cache.hits);
}

test "InlineCache: becomes monomorphic after one insert and hits on repeat" {
    var cache: InlineCache = .{};
    var class = testClass("Foo");
    var func = testFunc("bar");

    cache.insert(&class, &func);
    try testing.expectEqual(State.monomorphic, cache.state());

    try testing.expectEqual(@as(?*UserFunction, &func), cache.lookup(&class));
    try testing.expectEqual(@as(?*UserFunction, &func), cache.lookup(&class));
    try testing.expectEqual(@as(usize, 2), cache.hits);
}

test "InlineCache: a second distinct class makes it polymorphic" {
    var cache: InlineCache = .{};
    var a = testClass("A");
    var b = testClass("B");
    var func_a = testFunc("m");
    var func_b = testFunc("m");

    cache.insert(&a, &func_a);
    cache.insert(&b, &func_b);

    try testing.expectEqual(State.polymorphic, cache.state());
    try testing.expectEqual(@as(?*UserFunction, &func_a), cache.lookup(&a));
    try testing.expectEqual(@as(?*UserFunction, &func_b), cache.lookup(&b));
}

test "InlineCache: overflowing max_entries distinct classes goes megamorphic" {
    var cache: InlineCache = .{};
    var classes: [max_entries + 1]Class = undefined;
    var func = testFunc("m");
    for (&classes, 0..) |*c, i| {
        c.* = testClass("C");
        _ = i;
        cache.insert(c, &func);
    }

    try testing.expectEqual(State.megamorphic, cache.state());
    // The first `max_entries` classes were cached before overflow; the one
    // that tipped it over was not.
    try testing.expectEqual(@as(?*UserFunction, &func), cache.lookup(&classes[0]));
    try testing.expectEqual(@as(?*UserFunction, null), cache.lookup(&classes[max_entries]));
}

test "InlineCache: once megamorphic, insert no longer grows the cache" {
    var cache: InlineCache = .{};
    var func = testFunc("m");
    var classes: [max_entries]Class = undefined;
    for (&classes) |*c| {
        c.* = testClass("C");
        cache.insert(c, &func);
    }
    try testing.expectEqual(State.polymorphic, cache.state());

    var overflow_class = testClass("Overflow");
    cache.insert(&overflow_class, &func);
    try testing.expectEqual(State.megamorphic, cache.state());

    var another = testClass("Another");
    cache.insert(&another, &func);
    try testing.expectEqual(@as(?*UserFunction, null), cache.lookup(&another));
    try testing.expectEqual(@as(u8, max_entries), cache.len);
}

test "InlineCache: re-inserting an already-cached class is a no-op" {
    var cache: InlineCache = .{};
    var class = testClass("Foo");
    var func = testFunc("bar");

    cache.insert(&class, &func);
    cache.insert(&class, &func);

    try testing.expectEqual(State.monomorphic, cache.state());
}
