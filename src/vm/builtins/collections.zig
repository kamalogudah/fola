//! Array and Hash built-in methods shared by both engines (see
//! `../builtins.zig`): the ones with no engine-specific behaviour.

const std = @import("std");
const value = @import("value");
const b = @import("../builtins.zig");
const array = @import("../array.zig");
const hash = @import("../hash.zig");

const Value = value.Value;
const Closure = value.Closure;

fn mapHashError(err: hash.Error) b.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TypeMismatch => error.TypeMismatch,
        error.ArgumentError => error.ArgumentError,
        error.KeyError, error.IndexError => error.IndexError,
    };
}

/// Array methods, for engine context `Cx`.
pub fn Array(comptime Cx: type) type {
    return struct {
        const E = Cx.Error;

        /// Method name -> implementation.
        pub const table = b.Table(Cx, .{
            .{ "insert", insert },
            .{ "dig", dig },
            .{ "difference", difference },
            .{ "replace", replace },
            .{ "eql?", eql },
            .{ "<=>", cmp },
        });

        fn insert(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            if (args.len == 0) return error.ArgumentError;
            const list = recv.array;
            var at = try b.int(args[0]);
            const len: i64 = @intCast(list.items.len);
            if (args.len == 1) return recv;
            if (at < 0) at += len + 1;
            if (at < 0) return cx.raise("IndexError", "index out of range");
            while (list.items.len < at) list.append(cx.allocator, .{ .nil = {} }) catch return error.OutOfMemory;
            list.insertSlice(cx.allocator, @intCast(at), args[1..]) catch return error.OutOfMemory;
            return recv;
        }

        fn dig(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            if (args.len == 0) return error.ArgumentError;
            var current = recv;
            for (args) |key| {
                current = switch (current) {
                    .nil => return current,
                    .array => |list| array.at(list.items, try b.int(key)),
                    .hash => |t| (hash.get(t, cx.allocator, key) catch |err| return mapHashError(err)) orelse .{ .nil = {} },
                    else => return cx.raise("TypeError", "value does not have #dig method"),
                };
            }
            return current;
        }

        fn difference(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            const out = try b.newArray(cx);
            outer: for (recv.array.items) |item| {
                for (args) |other| {
                    if (other != .array) return error.TypeMismatch;
                    if (array.includes(other.array.items, item)) continue :outer;
                }
                out.append(cx.allocator, item) catch return error.OutOfMemory;
            }
            return .{ .array = out };
        }

        fn replace(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            if (args[0] != .array) return error.TypeMismatch;
            const items = cx.allocator.dupe(Value, args[0].array.items) catch return error.OutOfMemory;
            defer cx.allocator.free(items);
            recv.array.clearRetainingCapacity();
            recv.array.appendSlice(cx.allocator, items) catch return error.OutOfMemory;
            return recv;
        }

        fn eql(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            if (args[0] != .array or args[0].array.items.len != recv.array.items.len) return .{ .boolean = false };
            for (recv.array.items, args[0].array.items) |x, y| {
                if (std.meta.activeTag(x) != std.meta.activeTag(y) or !x.equals(y)) return .{ .boolean = false };
            }
            return .{ .boolean = true };
        }

        fn cmp(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            if (args[0] != .array) return .{ .nil = {} };
            const x = recv.array.items;
            const y = args[0].array.items;
            for (0..@min(x.len, y.len)) |i| {
                const order = x[i].compare(y[i]) catch return .{ .nil = {} };
                if (order != .eq) return .{ .integer = if (order == .lt) -1 else 1 };
            }
            return .{ .integer = if (x.len == y.len) 0 else if (x.len < y.len) -1 else 1 };
        }
    };
}

/// Hash methods, for engine context `Cx`.
pub fn Hash(comptime Cx: type) type {
    return struct {
        const E = Cx.Error;

        /// Method name -> implementation.
        pub const table = b.Table(Cx, .{
            .{ "slice", slice },
            .{ "assoc", assoc },
            .{ "rassoc", rassoc },
            .{ "flatten", flatten },
            .{ "replace", replace },
        });

        fn slice(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            const out = try b.newHash(cx);
            for (args) |key| {
                const found = hash.get(recv.hash, cx.allocator, key) catch |err| return mapHashError(err);
                if (found) |v| _ = hash.set(out, cx.allocator, key, v) catch |err| return mapHashError(err);
            }
            return .{ .hash = out };
        }

        fn pairs(cx: *Cx, recv: Value) E!*value.Array {
            const list = hash.toArray(cx.allocator, recv.hash) catch |err| return mapHashError(err);
            return cx.adoptArray(list);
        }

        fn assoc(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            for ((try pairs(cx, recv)).items) |pair| if (pair.array.items[0].equals(args[0])) return pair;
            return .{ .nil = {} };
        }

        fn rassoc(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            for ((try pairs(cx, recv)).items) |pair| if (pair.array.items[1].equals(args[0])) return pair;
            return .{ .nil = {} };
        }

        fn flatten(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 1);
            const depth: i64 = if (args.len == 1) try b.int(args[0]) else 1;
            const out = try b.newArray(cx);
            if (depth == 0) {
                out.appendSlice(cx.allocator, (try pairs(cx, recv)).items) catch return error.OutOfMemory;
                return .{ .array = out };
            }
            for ((try pairs(cx, recv)).items) |pair| {
                out.append(cx.allocator, pair.array.items[0]) catch return error.OutOfMemory;
                out.append(cx.allocator, pair.array.items[1]) catch return error.OutOfMemory;
            }
            if (depth > 1) {
                const flat = try b.newArray(cx);
                array.flattenInto(flat, cx.allocator, out.items, depth - 1) catch return error.OutOfMemory;
                return .{ .array = flat };
            }
            return .{ .array = out };
        }

        fn replace(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            if (args[0] != .hash) return error.TypeMismatch;
            const copy = hash.copy(cx.allocator, args[0].hash) catch |err| return mapHashError(err);
            recv.hash.entries = copy.entries;
            return recv;
        }
    };
}
