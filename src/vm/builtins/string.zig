//! String built-in methods shared by both engines (see `../builtins.zig`).
//!
//! Strings are immutable slices here, so only the non-mutating methods are
//! provided; a result that is a part of the receiver is a sub-slice of it.

const std = @import("std");
const value = @import("value");
const b = @import("../builtins.zig");

const Value = value.Value;
const Closure = value.Closure;

/// String methods, for engine context `Cx`.
pub fn String(comptime Cx: type) type {
    return struct {
        const E = Cx.Error;

        /// Method name -> implementation.
        pub const table = b.Table(Cx, .{
            .{ "+", plus },
            .{ "chomp", chomp },
            .{ "chop", chop },
            .{ "chr", chr },
            .{ "ord", ord },
            .{ "hex", hex },
            .{ "oct", oct },
            .{ "index", index },
            .{ "rindex", rindex },
            .{ "casecmp", casecmp },
            .{ "casecmp?", casecmpP },
            .{ "lines", lines },
            .{ "each_line", eachLine },
            .{ "swapcase", swapcase },
            .{ "center", center },
            .{ "ljust", ljust },
            .{ "rjust", rjust },
            .{ "count", count },
            .{ "delete", delete },
            .{ "rpartition", rpartition },
            .{ "codepoints", codepoints },
            .{ "ascii_only?", asciiOnly },
            .{ "b", self },
            .{ "getbyte", getbyte },
        });


        fn self(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return recv;
        }

        fn strArg(v: Value) E![]const u8 {
            return switch (v) {
                .string => |s| s,
                else => error.TypeMismatch,
            };
        }

        fn owned(cx: *Cx, buf: []u8) E!Value {
            return .{ .string = try cx.ownString(buf) };
        }

        fn plus(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            const other = try strArg(args[0]);
            const buf = cx.allocator.alloc(u8, recv.string.len + other.len) catch return error.OutOfMemory;
            @memcpy(buf[0..recv.string.len], recv.string);
            @memcpy(buf[recv.string.len..], other);
            return owned(cx, buf);
        }

        fn chomp(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 1);
            var s = recv.string;
            if (args.len == 1) {
                const suffix = try strArg(args[0]);
                if (suffix.len == 0) {
                    while (s.len > 0 and s[s.len - 1] == '\n') {
                        s = s[0 .. s.len - 1];
                        if (s.len > 0 and s[s.len - 1] == '\r') s = s[0 .. s.len - 1];
                    }
                } else if (std.mem.eql(u8, suffix, "\n")) {
                    s = chompNewline(s);
                } else if (std.mem.endsWith(u8, s, suffix)) {
                    s = s[0 .. s.len - suffix.len];
                }
                return .{ .string = s };
            }
            return .{ .string = chompNewline(s) };
        }

        fn chompNewline(s: []const u8) []const u8 {
            if (std.mem.endsWith(u8, s, "\r\n")) return s[0 .. s.len - 2];
            if (s.len > 0 and (s[s.len - 1] == '\n' or s[s.len - 1] == '\r')) return s[0 .. s.len - 1];
            return s;
        }

        fn chop(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const s = recv.string;
            if (s.len == 0) return recv;
            if (std.mem.endsWith(u8, s, "\r\n")) return .{ .string = s[0 .. s.len - 2] };
            var end = s.len - 1;
            while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
            return .{ .string = s[0..end] };
        }

        fn firstChar(s: []const u8) []const u8 {
            if (s.len == 0) return s;
            const len = std.unicode.utf8ByteSequenceLength(s[0]) catch 1;
            return s[0..@min(len, s.len)];
        }

        fn chr(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .string = firstChar(recv.string) };
        }

        fn ord(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const s = recv.string;
            if (s.len == 0) return cx.raise("ArgumentError", "empty string");
            const ch = firstChar(s);
            const cp = std.unicode.utf8Decode(ch) catch s[0];
            return .{ .integer = cp };
        }

        /// Parse `[sign][prefix]digits` (underscores allowed between digits)
        /// the way `String#hex` and `#oct` do; garbage stops the parse.
        fn parseBase(s_in: []const u8, default_base: u8) i64 {
            var s = std.mem.trimStart(u8, s_in, " \t\n\r");
            var negative = false;
            if (s.len > 0 and (s[0] == '-' or s[0] == '+')) {
                negative = s[0] == '-';
                s = s[1..];
            }
            var base = default_base;
            if (s.len > 1 and s[0] == '0') {
                switch (s[1]) {
                    'x', 'X' => {
                        if (default_base == 8 or default_base == 16) {
                            base = 16;
                            s = s[2..];
                        }
                    },
                    'b', 'B' => {
                        if (default_base == 8) {
                            base = 2;
                            s = s[2..];
                        }
                    },
                    'o', 'O' => {
                        if (default_base == 8) s = s[2..];
                    },
                    else => {},
                }
            }
            var result: i64 = 0;
            var previous_underscore = true;
            for (s) |c| {
                if (c == '_' and !previous_underscore) {
                    previous_underscore = true;
                    continue;
                }
                const digit = std.fmt.charToDigit(c, base) catch break;
                previous_underscore = false;
                result = std.math.mul(i64, result, base) catch break;
                result = std.math.add(i64, result, digit) catch break;
            }
            return if (negative) -result else result;
        }

        fn hex(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .integer = parseBase(recv.string, 16) };
        }

        fn oct(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            return .{ .integer = parseBase(recv.string, 8) };
        }

        /// The byte offset of character `chars` in `s`, or `null` past the end.
        fn byteOffset(s: []const u8, chars: usize) ?usize {
            var offset: usize = 0;
            var seen: usize = 0;
            while (seen < chars) : (seen += 1) {
                if (offset >= s.len) return null;
                offset += @min(std.unicode.utf8ByteSequenceLength(s[offset]) catch 1, s.len - offset);
            }
            return offset;
        }

        fn charCount(s: []const u8) usize {
            return std.unicode.utf8CountCodepoints(s) catch s.len;
        }

        fn index(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 2);
            const needle = try strArg(args[0]);
            const s = recv.string;
            var start_char: i64 = if (args.len == 2) try b.int(args[1]) else 0;
            const total: i64 = @intCast(charCount(s));
            if (start_char < 0) start_char += total;
            if (start_char < 0 or start_char > total) return .{ .nil = {} };
            const from = byteOffset(s, @intCast(start_char)) orelse return .{ .nil = {} };
            const found = std.mem.indexOfPos(u8, s, from, needle) orelse return .{ .nil = {} };
            return .{ .integer = @intCast(charCount(s[0..found])) };
        }

        fn rindex(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 2);
            const needle = try strArg(args[0]);
            const s = recv.string;
            var limit = s.len;
            if (args.len == 2) {
                var chars = try b.int(args[1]);
                const total: i64 = @intCast(charCount(s));
                if (chars < 0) chars += total;
                if (chars < 0) return .{ .nil = {} };
                const at = byteOffset(s, @intCast(@min(chars, total))) orelse s.len;
                limit = @min(s.len, at + needle.len);
            }
            const found = std.mem.lastIndexOf(u8, s[0..limit], needle) orelse return .{ .nil = {} };
            return .{ .integer = @intCast(charCount(s[0..found])) };
        }

        fn casecmp(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            if (args[0] != .string) return .{ .nil = {} };
            const x = recv.string;
            const y = args[0].string;
            for (0..@min(x.len, y.len)) |i| {
                const l = std.ascii.toLower(x[i]);
                const r = std.ascii.toLower(y[i]);
                if (l != r) return .{ .integer = if (l < r) -1 else 1 };
            }
            return .{ .integer = if (x.len == y.len) 0 else if (x.len < y.len) -1 else 1 };
        }

        fn casecmpP(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            if (args[0] != .string) return .{ .nil = {} };
            return .{ .boolean = std.ascii.eqlIgnoreCase(recv.string, args[0].string) };
        }

        /// The next line of `s` from `pos`, including its newline.
        fn nextLine(s: []const u8, pos: *usize) ?[]const u8 {
            if (pos.* >= s.len) return null;
            const start = pos.*;
            const end = if (std.mem.indexOfScalarPos(u8, s, start, '\n')) |nl| nl + 1 else s.len;
            pos.* = end;
            return s[start..end];
        }

        fn lines(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const list = try b.newArray(cx);
            var pos: usize = 0;
            while (nextLine(recv.string, &pos)) |line| list.append(cx.allocator, .{ .string = line }) catch return error.OutOfMemory;
            return .{ .array = list };
        }

        fn eachLine(cx: *Cx, recv: Value, args: []const Value, block: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const blk = try b.needBlock(block);
            var pos: usize = 0;
            while (nextLine(recv.string, &pos)) |line| _ = try cx.callBlock(blk, &.{.{ .string = line }});
            return recv;
        }

        fn swapcase(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const buf = cx.allocator.dupe(u8, recv.string) catch return error.OutOfMemory;
            for (buf) |*c| c.* = if (std.ascii.isUpper(c.*)) std.ascii.toLower(c.*) else std.ascii.toUpper(c.*);
            return owned(cx, buf);
        }

        /// Pad `recv` to `width` characters with `pad`: `left` and `right`
        /// are the shares of the padding on each side, in 0..=2 halves.
        fn padded(cx: *Cx, recv: Value, args: []const Value, mode: enum { left, right, both }) E!Value {
            try b.arity(args, 1, 2);
            const width = try b.int(args[0]);
            const pad: []const u8 = if (args.len == 2) try strArg(args[1]) else " ";
            if (pad.len == 0) return cx.raise("ArgumentError", "zero width padding");
            const s = recv.string;
            const have: i64 = @intCast(charCount(s));
            if (width <= have) return recv;
            const total: usize = @intCast(width - have);
            const before: usize = switch (mode) {
                .left => total,
                .right => 0,
                .both => total / 2,
            };
            const after = total - before;
            var out: std.ArrayList(u8) = .empty;
            try fill(cx, &out, pad, before);
            out.appendSlice(cx.allocator, s) catch return error.OutOfMemory;
            try fill(cx, &out, pad, after);
            return owned(cx, out.toOwnedSlice(cx.allocator) catch return error.OutOfMemory);
        }

        /// Append `chars` characters of `pad`, repeated as needed.
        fn fill(cx: *Cx, out: *std.ArrayList(u8), pad: []const u8, chars: usize) E!void {
            var written: usize = 0;
            var pos: usize = 0;
            while (written < chars) : (written += 1) {
                if (pos >= pad.len) pos = 0;
                const len = @min(std.unicode.utf8ByteSequenceLength(pad[pos]) catch 1, pad.len - pos);
                out.appendSlice(cx.allocator, pad[pos .. pos + len]) catch return error.OutOfMemory;
                pos += len;
            }
        }

        fn center(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return padded(cx, recv, args, .both);
        }

        fn ljust(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return padded(cx, recv, args, .right);
        }

        fn rjust(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            return padded(cx, recv, args, .left);
        }

        /// Whether the byte `c` is in the `tr`-style sets (`"a-z"`, `"^aeiou"`);
        /// it must be in every one.
        fn inSets(sets: []const Value, c: u8) E!bool {
            for (sets) |set_value| {
                const set = try strArg(set_value);
                const negate = set.len > 1 and set[0] == '^';
                const body = if (negate) set[1..] else set;
                var found = false;
                var i: usize = 0;
                while (i < body.len) : (i += 1) {
                    if (i + 2 < body.len and body[i + 1] == '-') {
                        if (c >= body[i] and c <= body[i + 2]) found = true;
                        i += 2;
                    } else if (body[i] == '\\' and i + 1 < body.len) {
                        i += 1;
                        if (body[i] == c) found = true;
                    } else if (body[i] == c) found = true;
                }
                if (found == negate) return false;
            }
            return true;
        }

        fn count(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            if (args.len == 0) return error.ArgumentError;
            var n: i64 = 0;
            for (recv.string) |c| if (try inSets(args, c)) {
                n += 1;
            };
            return .{ .integer = n };
        }

        fn delete(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            if (args.len == 0) return error.ArgumentError;
            var out: std.ArrayList(u8) = .empty;
            for (recv.string) |c| if (!try inSets(args, c)) out.append(cx.allocator, c) catch return error.OutOfMemory;
            return owned(cx, out.toOwnedSlice(cx.allocator) catch return error.OutOfMemory);
        }

        fn rpartition(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            const sep = try strArg(args[0]);
            const s = recv.string;
            if (std.mem.lastIndexOf(u8, s, sep)) |at| {
                return b.arrayOf(cx, &.{
                    .{ .string = s[0..at] },
                    .{ .string = s[at .. at + sep.len] },
                    .{ .string = s[at + sep.len ..] },
                });
            }
            return b.arrayOf(cx, &.{ .{ .string = "" }, .{ .string = "" }, recv });
        }

        fn codepoints(cx: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            const list = try b.newArray(cx);
            var view = std.unicode.Utf8View.init(recv.string) catch return cx.raise("ArgumentError", "invalid byte sequence in UTF-8");
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| list.append(cx.allocator, .{ .integer = cp }) catch return error.OutOfMemory;
            return .{ .array = list };
        }

        fn asciiOnly(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 0, 0);
            for (recv.string) |c| if (c >= 0x80) return .{ .boolean = false };
            return .{ .boolean = true };
        }

        fn getbyte(_: *Cx, recv: Value, args: []const Value, _: ?*Closure) E!Value {
            try b.arity(args, 1, 1);
            var i = try b.int(args[0]);
            const s = recv.string;
            if (i < 0) i += @intCast(s.len);
            if (i < 0 or i >= s.len) return .{ .nil = {} };
            return .{ .integer = s[@intCast(i)] };
        }
    };
}
