//! Integer and Float built-in methods (see `../builtins.zig` for the engine
//! context contract). A `big_integer` receiver answers the subset of
//! Integer methods that don't need `i64` arithmetic.

const std = @import("std");
const value = @import("value");
const b = @import("../builtins.zig");

const Value = value.Value;
const Closure = value.Closure;

/// Integer methods, for engine context `Cx`.
pub fn Integer(comptime Cx: type) type {
    return struct {
        const E = Cx.Error;

        /// Method name -> implementation.
        pub const table = b.Table(Cx, .{
            .{ "<=>", cmp },
            .{ "to_i", toI },
            .{ "to_int", toI },
            .{ "to_f", toF },
            .{ "to_s", toS },
            .{ "inspect", toS },
            .{ "to_sym", toSym },
            .{ "chr", chr },
            .{ "ord", ord },
            .{ "ceil", ceil },
            .{ "floor", floor },
            .{ "truncate", truncate },
            .{ "round", round },
            .{ "abs", abs },
            .{ "magnitude", abs },
            .{ "even?", even },
            .{ "odd?", odd },
            .{ "zero?", zero },
            .{ "nonzero?", nonzero },
            .{ "positive?", positive },
            .{ "negative?", negative },
            .{ "finite?", finite },
            .{ "infinite?", infinite },
            .{ "nan?", nan },
            .{ "succ", succ },
            .{ "next", succ },
            .{ "pred", pred },
            .{ "upto", upto },
            .{ "downto", downto },
            .{ "times", times },
            .{ "step", step },
            .{ "gcd", gcd },
            .{ "lcm", lcm },
            .{ "divmod", divmod },
            .{ "fdiv", fdiv },
            .{ "modulo", modulo },
            .{ "remainder", remainder },
            .{ "div", div },
            .{ "between?", between },
            .{ "clamp", clamp },
        });

        fn cmp(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            return b.spaceship(recv, args[0]);
        }

        /// The receiver as an `i64`; a big integer answers only the methods
        /// that check `recv == .big_integer` first.
        fn small(recv: Value) E!i64 {
            return switch (recv) {
                .integer => |v| v,
                else => error.TypeMismatch,
            };
        }

        fn toI(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return recv;
        }

        fn toF(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return switch (recv) {
                .big_integer => |bi| .{ .float = bi.managed.toFloat(f64, .nearest_even)[0] },
                else => .{ .float = @floatFromInt(try small(recv)) },
            };
        }

        /// `to_s`/`to_s(base)`: base defaults to 10; any other base 2-36.
        fn toS(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 1);
            const base: u8 = if (args.len == 1) blk: {
                const n = try b.int(args[0]);
                if (n < 2 or n > 36) return error.ArgumentError;
                break :blk @intCast(n);
            } else 10;
            if (recv == .big_integer) {
                const s = recv.big_integer.managed.toString(cx.allocator, base, .lower) catch return error.OutOfMemory;
                return .{ .string = try cx.ownString(s) };
            }
            const buf = intToStringBase(cx.allocator, try small(recv), base) catch return error.OutOfMemory;
            return .{ .string = try cx.ownString(buf) };
        }

        fn toSym(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const s = try b.printString(cx, "{d}", .{try small(recv)});
            return .{ .symbol = s.string };
        }

        fn chr(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const v = try small(recv);
            if (v < 0 or v > 255) return error.ArgumentError;
            const buf = cx.allocator.alloc(u8, 1) catch return error.OutOfMemory;
            buf[0] = @intCast(v);
            return .{ .string = try cx.ownString(buf) };
        }

        fn ord(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .integer = try small(recv) };
        }

        fn ceil(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return roundInteger(recv, args, .ceil);
        }
        fn floor(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return roundInteger(recv, args, .floor);
        }
        fn truncate(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return roundInteger(recv, args, .truncate);
        }
        fn round(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return roundInteger(recv, args, .round);
        }

        /// `ceil`/`floor`/`truncate`/`round` with an optional negative
        /// `ndigits` (`1234.round(-2) == 1200`). A non-negative `ndigits`
        /// is a no-op: an Integer has no fractional digits to round away.
        fn roundInteger(recv: Value, args: []const Value, mode: RoundMode) E!Value {
            try b.arity(args, 0, 1);
            const v = try small(recv);
            const ndigits: i64 = if (args.len == 1) try b.int(args[0]) else 0;
            if (ndigits >= 0) return .{ .integer = v };
            const digits: u6 = @intCast(@min(-ndigits, 18));
            const p = std.math.pow(i64, 10, digits);
            const q = @divFloor(v, p);
            const rem = v - q * p; // 0 <= rem < p
            const result: i64 = switch (mode) {
                .floor => q * p,
                .ceil => if (rem == 0) q * p else (q + 1) * p,
                .truncate => if (v < 0) (if (rem == 0) q * p else (q + 1) * p) else q * p,
                .round => if (rem * 2 >= p) (q + 1) * p else q * p,
            };
            return .{ .integer = result };
        }

        fn abs(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            if (recv == .big_integer) {
                const result = cx.allocator.create(value.BigInteger) catch return error.OutOfMemory;
                result.managed = std.math.big.int.Managed.init(cx.allocator) catch return error.OutOfMemory;
                result.managed.copy(recv.big_integer.managed.toConst()) catch return error.OutOfMemory;
                result.managed.abs();
                return .{ .big_integer = result };
            }
            const v = try small(recv);
            return if (v < 0) (Value{ .integer = 0 }).sub(recv, cx.allocator) catch |err| b.mapOpError(err) else recv;
        }

        fn even(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            if (recv == .big_integer) return .{ .boolean = recv.big_integer.managed.isEven() };
            return .{ .boolean = @mod(try small(recv), 2) == 0 };
        }

        fn odd(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            if (recv == .big_integer) return .{ .boolean = recv.big_integer.managed.isOdd() };
            return .{ .boolean = @mod(try small(recv), 2) != 0 };
        }

        /// -1, 0 or 1 for the receiver's sign.
        fn sign(recv: Value) E!i2 {
            if (recv == .big_integer) {
                const m = recv.big_integer.managed;
                if (m.eqlZero()) return 0;
                return if (m.isPositive()) 1 else -1;
            }
            return @intCast(std.math.sign(try small(recv)));
        }

        fn zero(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .boolean = try sign(recv) == 0 };
        }

        fn nonzero(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return if (try sign(recv) == 0) .{ .nil = {} } else recv;
        }

        fn positive(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .boolean = try sign(recv) > 0 };
        }

        fn negative(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .boolean = try sign(recv) < 0 };
        }

        fn finite(_: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .boolean = true };
        }

        fn infinite(_: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .nil = {} };
        }

        fn nan(_: *Cx, _: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .boolean = false };
        }

        fn succ(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return recv.add(.{ .integer = 1 }, cx.allocator) catch |err| b.mapOpError(err);
        }

        fn pred(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return recv.sub(.{ .integer = 1 }, cx.allocator) catch |err| b.mapOpError(err);
        }

        fn upto(cx: *Cx, recv: Value, args: []const Value, block: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            const v = try small(recv);
            const limit = try b.int(args[0]);
            const blk = try b.needBlock(block);
            var i = v;
            while (i <= limit) : (i += 1) _ = try cx.callBlock(blk, &.{.{ .integer = i }});
            return recv;
        }

        fn downto(cx: *Cx, recv: Value, args: []const Value, block: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            const v = try small(recv);
            const limit = try b.int(args[0]);
            const blk = try b.needBlock(block);
            var i = v;
            while (i >= limit) : (i -= 1) _ = try cx.callBlock(blk, &.{.{ .integer = i }});
            return recv;
        }

        /// Without a block, `n.times` hands back the Array of `0...n` it
        /// would yield (there is no general Enumerator).
        fn times(cx: *Cx, recv: Value, args: []const Value, block: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const v = try small(recv);
            const blk = block orelse {
                const list = try b.newArray(cx);
                var i: i64 = 0;
                while (i < v) : (i += 1) list.append(cx.allocator, .{ .integer = i }) catch return error.OutOfMemory;
                return .{ .array = list };
            };
            var i: i64 = 0;
            while (i < v) : (i += 1) _ = try cx.callBlock(blk, &.{.{ .integer = i }});
            return recv;
        }

        fn step(cx: *Cx, recv: Value, args: []const Value, block: ?*Closure) E!Value {
            try b.arity(args, 1, 2);
            const v = try small(recv);
            const limit = try b.int(args[0]);
            const stride: i64 = if (args.len == 2) try b.int(args[1]) else 1;
            if (stride == 0) return error.ArgumentError;
            const blk = try b.needBlock(block);
            var i = v;
            if (stride > 0) {
                while (i <= limit) : (i += stride) _ = try cx.callBlock(blk, &.{.{ .integer = i }});
            } else {
                while (i >= limit) : (i += stride) _ = try cx.callBlock(blk, &.{.{ .integer = i }});
            }
            return recv;
        }

        fn gcd(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            const g: u64 = std.math.gcd(@abs(try small(recv)), @abs(try b.int(args[0])));
            return .{ .integer = @intCast(g) };
        }

        fn lcm(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            if (recv == .big_integer or args[0] == .big_integer) return bigLcm(cx, recv, args[0]);
            const v = try small(recv);
            const other = try b.int(args[0]);
            if (v == 0 or other == 0) return .{ .integer = 0 };
            const av: u64 = @abs(v);
            const ao: u64 = @abs(other);
            const g: u64 = std.math.gcd(av, ao);
            return .{ .integer = @intCast((av / g) * ao) };
        }

        fn isZeroInt(v: Value) bool {
            return switch (v) {
                .integer => |i| i == 0,
                .big_integer => |big| big.managed.eqlZero(),
                else => false,
            };
        }

        fn absInt(cx: *Cx, v: Value) E!Value {
            const is_negative = switch (v) {
                .integer => |i| i < 0,
                .big_integer => |big| !big.managed.isPositive() and !big.managed.eqlZero(),
                else => return error.TypeMismatch,
            };
            if (!is_negative) return v;
            return (Value{ .integer = 0 }).sub(v, cx.allocator) catch |err| b.mapOpError(err);
        }

        /// `lcm` when either side is a big integer: `|a| / gcd * |b|`, with
        /// the gcd found by Euclid's algorithm on the generic Integer ops.
        fn bigLcm(cx: *Cx, a: Value, c: Value) E!Value {
            if ((a != .integer and a != .big_integer) or (c != .integer and c != .big_integer)) return error.TypeMismatch;
            if (isZeroInt(a) or isZeroInt(c)) return .{ .integer = 0 };
            const x = try absInt(cx, a);
            const y = try absInt(cx, c);
            var g = x;
            var r = y;
            while (!isZeroInt(r)) {
                const next = g.mod(r, cx.allocator) catch |err| return b.mapOpError(err);
                g = r;
                r = next;
            }
            const quotient = x.div(g, cx.allocator) catch |err| return b.mapOpError(err);
            return quotient.mul(y, cx.allocator) catch |err| b.mapOpError(err);
        }

        fn divmod(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            const v = try small(recv);
            const other = try b.int(args[0]);
            if (other == 0) return error.DivisionByZero;
            return b.arrayOf(cx, &.{ .{ .integer = @divFloor(v, other) }, .{ .integer = @mod(v, other) } });
        }

        fn fdiv(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            return .{ .float = @as(f64, @floatFromInt(try small(recv))) / try b.float(args[0]) };
        }

        fn modulo(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            return recv.mod(args[0], cx.allocator) catch |err| b.mapOpError(err);
        }

        fn remainder(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            const other = try b.int(args[0]);
            if (other == 0) return error.DivisionByZero;
            return .{ .integer = @rem(try small(recv), other) };
        }

        fn div(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            const other = try b.int(args[0]);
            if (other == 0) return error.DivisionByZero;
            return .{ .integer = @divFloor(try small(recv), other) };
        }

        fn between(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return comparableBetween(recv, args);
        }

        fn clamp(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return comparableClamp(recv, args);
        }
    };
}

/// Float methods, for engine context `Cx`.
pub fn Float(comptime Cx: type) type {
    return struct {
        const E = Cx.Error;

        /// Method name -> implementation.
        pub const table = b.Table(Cx, .{
            .{ "<=>", cmp },
            .{ "to_i", toI },
            .{ "to_int", toI },
            .{ "to_f", toF },
            .{ "to_s", toS },
            .{ "inspect", toS },
            .{ "to_r", toR },
            .{ "ceil", ceil },
            .{ "floor", floor },
            .{ "truncate", truncate },
            .{ "round", round },
            .{ "abs", abs },
            .{ "magnitude", abs },
            .{ "finite?", finite },
            .{ "infinite?", infinite },
            .{ "nan?", nan },
            .{ "zero?", zero },
            .{ "nonzero?", nonzero },
            .{ "positive?", positive },
            .{ "negative?", negative },
            .{ "divmod", divmod },
            .{ "modulo", modulo },
            .{ "quo", quo },
            .{ "fdiv", quo },
            .{ "between?", between },
            .{ "clamp", clamp },
        });

        fn cmp(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            return b.spaceship(recv, args[0]);
        }

        fn toI(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return wholeFloatToInteger(cx.allocator, @trunc(recv.float));
        }

        fn toF(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return recv;
        }

        /// `to_s`: always includes a decimal point (`5.0`, not `5`), with
        /// `Infinity`/`-Infinity`/`NaN` for the non-finite cases.
        fn toS(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            var out: std.Io.Writer.Allocating = .init(cx.allocator);
            defer out.deinit();
            writeFloatToS(&out.writer, recv.float) catch return error.OutOfMemory;
            const buf = out.toOwnedSlice() catch return error.OutOfMemory;
            return .{ .string = try cx.ownString(buf) };
        }

        /// `to_r`: the exact rational equal to the Float's bit pattern, as
        /// a `[numerator, denominator]` Array (there's no `Rational` value
        /// type). Denominators needing more than 62 bits are a
        /// `TypeMismatch`.
        fn toR(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const v = recv.float;
            if (!std.math.isFinite(v)) return error.TypeMismatch;
            if (v == @trunc(v) and @abs(v) < 9.0e18) {
                return b.arrayOf(cx, &.{ .{ .integer = @intFromFloat(v) }, .{ .integer = 1 } });
            }
            const fr = std.math.frexp(v);
            var mantissa: i64 = @intFromFloat(fr.significand * @as(f64, @floatFromInt(@as(i64, 1) << 53)));
            var shift: i64 = 53 - @as(i64, fr.exponent);
            while (mantissa != 0 and @mod(mantissa, 2) == 0 and shift > 0) {
                mantissa = @divExact(mantissa, 2);
                shift -= 1;
            }
            if (shift > 62 or shift < 0) return error.TypeMismatch;
            const denominator: i64 = @as(i64, 1) << @as(u6, @intCast(shift));
            return b.arrayOf(cx, &.{ .{ .integer = mantissa }, .{ .integer = denominator } });
        }

        fn ceil(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return roundFloat(cx, recv.float, args, .ceil);
        }
        fn floor(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return roundFloat(cx, recv.float, args, .floor);
        }
        fn truncate(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return roundFloat(cx, recv.float, args, .truncate);
        }
        fn round(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return roundFloat(cx, recv.float, args, .round);
        }

        /// `ceil`/`floor`/`truncate`/`round` with an optional `ndigits`. A
        /// non-positive `ndigits` (the default) rounds to a whole number
        /// and returns an Integer; a positive one rounds to that many
        /// fractional digits and returns a Float.
        fn roundFloat(cx: *Cx, v: f64, args: []const Value, mode: RoundMode) E!Value {
            try b.arity(args, 0, 1);
            const ndigits: i64 = if (args.len == 1) try b.int(args[0]) else 0;
            if (ndigits <= 0) {
                var scaled = v;
                if (ndigits < 0) {
                    const p = std.math.pow(f64, 10, @as(f64, @floatFromInt(-ndigits)));
                    scaled = mode.apply(v / p) * p;
                } else {
                    scaled = mode.apply(v);
                }
                return wholeFloatToInteger(cx.allocator, @round(scaled));
            }
            const p = std.math.pow(f64, 10, @as(f64, @floatFromInt(ndigits)));
            return .{ .float = mode.apply(v * p) / p };
        }

        fn abs(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .float = @abs(recv.float) };
        }

        fn finite(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .boolean = std.math.isFinite(recv.float) };
        }

        fn infinite(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const v = recv.float;
            if (std.math.isPositiveInf(v)) return .{ .integer = 1 };
            if (std.math.isNegativeInf(v)) return .{ .integer = -1 };
            return .{ .nil = {} };
        }

        fn nan(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .boolean = std.math.isNan(recv.float) };
        }

        fn zero(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .boolean = recv.float == 0 };
        }

        fn nonzero(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return if (recv.float == 0) .{ .nil = {} } else recv;
        }

        fn positive(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .boolean = recv.float > 0 };
        }

        fn negative(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .boolean = recv.float < 0 };
        }

        fn divmod(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            const v = recv.float;
            const other = try b.float(args[0]);
            if (other == 0) return error.DivisionByZero;
            const q = @floor(v / other);
            return b.arrayOf(cx, &.{ try wholeFloatToInteger(cx.allocator, q), .{ .float = v - q * other } });
        }

        fn modulo(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            return recv.mod(args[0], cx.allocator) catch |err| b.mapOpError(err);
        }

        fn quo(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            const other = try b.float(args[0]);
            if (other == 0) return error.DivisionByZero;
            return .{ .float = recv.float / other };
        }

        fn between(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return comparableBetween(recv, args);
        }

        fn clamp(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return comparableClamp(recv, args);
        }
    };
}

const RoundMode = enum {
    ceil,
    floor,
    truncate,
    round,

    fn apply(mode: RoundMode, x: f64) f64 {
        return switch (mode) {
            .ceil => @ceil(x),
            .floor => @floor(x),
            .truncate => @trunc(x),
            .round => @round(x),
        };
    }
};

/// `Comparable#between?(min, max)`.
pub fn comparableBetween(recv: Value, args: []const Value) b.Error!Value {
    try b.arity(args, 2, 2);
    const low = recv.compare(args[0]) catch return error.TypeMismatch;
    const high = recv.compare(args[1]) catch return error.TypeMismatch;
    return .{ .boolean = low != .lt and high != .gt };
}

/// `Comparable#clamp(min, max)`.
pub fn comparableClamp(recv: Value, args: []const Value) b.Error!Value {
    try b.arity(args, 2, 2);
    if ((args[0].compare(args[1]) catch return error.TypeMismatch) == .gt) return error.ArgumentError;
    if ((recv.compare(args[0]) catch return error.TypeMismatch) == .lt) return args[0];
    if ((recv.compare(args[1]) catch return error.TypeMismatch) == .gt) return args[1];
    return recv;
}

/// `Float#to_s`'s text: always with a decimal point (`5.0`), and
/// `Infinity`/`-Infinity`/`NaN` for the non-finite values.
pub fn writeFloatToS(w: *std.Io.Writer, v: f64) std.Io.Writer.Error!void {
    if (std.math.isNan(v)) return w.writeAll("NaN");
    if (std.math.isPositiveInf(v)) return w.writeAll("Infinity");
    if (std.math.isNegativeInf(v)) return w.writeAll("-Infinity");
    var buf: [64]u8 = undefined;
    const digits = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return w.print("{d}", .{v});
    try w.writeAll(digits);
    if (std.mem.indexOfAny(u8, digits, ".eE") == null) try w.writeAll(".0");
}

/// A finite, already-whole Float as an Integer: an `i64` when it fits,
/// else a big integer (`1e20.to_i` is `100000000000000000000`).
pub fn wholeFloatToInteger(allocator: std.mem.Allocator, whole: f64) b.Error!Value {
    if (!std.math.isFinite(whole)) return error.TypeMismatch;
    // 2^63 is exactly representable; every f64 below it in magnitude is
    // within range (and -2^63 itself is `minInt(i64)`).
    const limit: f64 = 9223372036854775808.0;
    if (whole >= -limit and whole < limit) return .{ .integer = @intFromFloat(whole) };
    const big = allocator.create(value.BigInteger) catch return error.OutOfMemory;
    big.managed = std.math.big.int.Managed.init(allocator) catch return error.OutOfMemory;
    // An f64's integer part needs at most 1024 bits.
    big.managed.ensureCapacity(std.math.big.int.calcTwosCompLimbCount(1025)) catch return error.OutOfMemory;
    var m = big.managed.toMutable();
    _ = m.setFloat(whole, .trunc);
    big.managed.setMetadata(m.positive, m.len);
    return .{ .big_integer = big };
}

/// `v` written in `base` (2-36), lowercase, with a leading `-` if negative.
pub fn intToStringBase(allocator: std.mem.Allocator, v: i64, base: u8) error{OutOfMemory}![]u8 {
    const digits = "0123456789abcdefghijklmnopqrstuvwxyz";
    var buf: [70]u8 = undefined;
    var i: usize = buf.len;
    var rest: u64 = @abs(v);
    if (rest == 0) {
        i -= 1;
        buf[i] = '0';
    }
    while (rest > 0) {
        i -= 1;
        buf[i] = digits[@intCast(rest % base)];
        rest /= base;
    }
    if (v < 0) {
        i -= 1;
        buf[i] = '-';
    }
    return allocator.dupe(u8, buf[i..]);
}
