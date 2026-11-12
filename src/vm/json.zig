//! JSON lexing, parsing, and generation backing the `JSON` builtin module
//! (`JSON.parse`, `JSON.generate`, `JSON.pretty_generate`, and `#to_json`).
//!
//! `parse` is a recursive-descent parser over a small lexer (`Lexer`) that
//! builds runtime values directly: objects become Hashes (keyed by Symbols
//! when `symbolize_names` is set, else Strings), arrays become Arrays, and
//! numbers become Integers (promoted to big integers when they overflow
//! `i64`) or Floats. `Generator` serializes values back to text, delegating
//! anything that isn't a plain JSON value (user objects, classes, ...) to
//! a caller-supplied hook, which is how `eval.zig` honors a user-defined
//! `to_json`. Neither half touches the AST or an environment, so both are
//! unit-tested directly from this file.

const std = @import("std");
const value = @import("value");
const hash = @import("hash.zig");
const array = @import("array.zig");

const Allocator = std.mem.Allocator;
const Value = value.Value;

/// The default limit on how deeply arrays and objects may nest, as in
/// Ruby's `json`; `0` means unlimited.
pub const default_max_nesting = 100;

//------------------------------------------------------------------------------
// Lexer
//------------------------------------------------------------------------------

/// One lexical token of JSON text.
pub const Token = struct {
    kind: Kind,
    /// The token's bytes in the source (a string token's include its
    /// quotes; its escapes are decoded later by `decodeString`).
    text: []const u8,
    start: usize,

    /// What a token is.
    pub const Kind = enum {
        begin_object,
        end_object,
        begin_array,
        end_array,
        colon,
        comma,
        string,
        number,
        true,
        false,
        null,
        nan,
        infinity,
        minus_infinity,
        eof,
        invalid,
    };
};

/// Splits JSON text into tokens, skipping whitespace. A malformed token
/// (an unterminated string, a bad number, a stray character) comes back as
/// `.invalid`, so the parser reports it at the right offset.
pub const Lexer = struct {
    source: []const u8,
    pos: usize = 0,

    /// A lexer at the start of `source`.
    pub fn init(source: []const u8) Lexer {
        return .{ .source = source };
    }

    /// The next token; `.eof` at the end, repeatedly.
    pub fn next(self: *Lexer) Token {
        self.skipWhitespace();
        const start = self.pos;
        if (start >= self.source.len) return .{ .kind = .eof, .text = "", .start = start };
        const kind: Token.Kind = switch (self.source[start]) {
            '{' => self.single(.begin_object),
            '}' => self.single(.end_object),
            '[' => self.single(.begin_array),
            ']' => self.single(.end_array),
            ':' => self.single(.colon),
            ',' => self.single(.comma),
            '"' => self.string(),
            '-', '0'...'9' => if (self.word("-Infinity")) .minus_infinity else self.number(),
            else => if (self.word("true"))
                .true
            else if (self.word("false"))
                .false
            else if (self.word("null"))
                .null
            else if (self.word("NaN"))
                .nan
            else if (self.word("Infinity"))
                .infinity
            else
                .invalid,
        };
        return .{ .kind = kind, .text = self.source[start..self.pos], .start = start };
    }

    fn skipWhitespace(self: *Lexer) void {
        while (self.pos < self.source.len) : (self.pos += 1) {
            switch (self.source[self.pos]) {
                ' ', '\t', '\n', '\r' => {},
                else => return,
            }
        }
    }

    fn single(self: *Lexer, kind: Token.Kind) Token.Kind {
        self.pos += 1;
        return kind;
    }

    /// Consume the literal `text` if it's next and not run on into an
    /// identifier (`nullx`).
    fn word(self: *Lexer, text: []const u8) bool {
        if (!std.mem.startsWith(u8, self.source[self.pos..], text)) return false;
        const end = self.pos + text.len;
        if (end < self.source.len and (std.ascii.isAlphanumeric(self.source[end]) or self.source[end] == '_')) return false;
        self.pos = end;
        return true;
    }

    /// A string runs to the next unescaped `"`. Raw control characters
    /// aren't allowed inside one; escapes are checked by `decodeString`.
    fn string(self: *Lexer) Token.Kind {
        var i = self.pos + 1;
        while (i < self.source.len) : (i += 1) {
            switch (self.source[i]) {
                '"' => {
                    self.pos = i + 1;
                    return .string;
                },
                '\\' => i += 1,
                0...0x1f => break,
                else => {},
            }
        }
        return .invalid;
    }

    /// `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`
    fn number(self: *Lexer) Token.Kind {
        const s = self.source;
        var i = self.pos;
        if (s[i] == '-') i += 1;
        if (i >= s.len or !std.ascii.isDigit(s[i])) return .invalid;
        if (s[i] == '0') {
            i += 1;
            if (i < s.len and std.ascii.isDigit(s[i])) return .invalid;
        } else {
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        }
        if (i < s.len and s[i] == '.') {
            i += 1;
            if (i >= s.len or !std.ascii.isDigit(s[i])) return .invalid;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        }
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            i += 1;
            if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
            if (i >= s.len or !std.ascii.isDigit(s[i])) return .invalid;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        }
        self.pos = i;
        return .number;
    }
};

//------------------------------------------------------------------------------
// Parser
//------------------------------------------------------------------------------

/// How `parse` (`JSON.parse`) maps JSON onto Fola values.
pub const ParseOptions = struct {
    /// Key objects by Symbol (`{a: 1}`) rather than String (`{"a" => 1}`).
    symbolize_names: bool = true,
    /// `0` for unlimited.
    max_nesting: usize = default_max_nesting,
    /// Accept `NaN`, `Infinity`, and `-Infinity`.
    allow_nan: bool = false,
};

/// `SyntaxError` is `JSON::ParserError`; `NestingError` is
/// `JSON::NestingError` (deeper than `max_nesting`).
pub const ParseError = error{ OutOfMemory, SyntaxError, NestingError };

/// Why a parse failed, for the `JSON::ParserError`/`JSON::NestingError`
/// message.
pub const Failure = struct {
    message: []const u8 = "",
};

/// Parse the JSON text `source` into a runtime value. On `SyntaxError` or
/// `NestingError`, `failure.message` says what went wrong, in Ruby's words.
pub fn parse(allocator: Allocator, source: []const u8, options: ParseOptions, failure: *Failure) ParseError!Value {
    var parser: Parser = .{ .allocator = allocator, .lexer = .init(source), .options = options, .failure = failure };
    const result = try parser.parseValue(parser.lexer.next());
    const trailing = parser.lexer.next();
    if (trailing.kind != .eof) return parser.unexpected(trailing);
    return result;
}

const Parser = struct {
    allocator: Allocator,
    lexer: Lexer,
    options: ParseOptions,
    failure: *Failure,
    depth: usize = 0,

    fn parseValue(self: *Parser, token: Token) ParseError!Value {
        return switch (token.kind) {
            .begin_object => self.parseObject(),
            .begin_array => self.parseArray(),
            .string => .{ .string = try self.decode(token) },
            .number => self.parseNumber(token.text),
            .true => .{ .boolean = true },
            .false => .{ .boolean = false },
            .null => .{ .nil = {} },
            .nan, .infinity, .minus_infinity => if (self.options.allow_nan) .{ .float = switch (token.kind) {
                .nan => std.math.nan(f64),
                .infinity => std.math.inf(f64),
                else => -std.math.inf(f64),
            } } else self.unexpected(token),
            else => self.unexpected(token),
        };
    }

    fn parseObject(self: *Parser) ParseError!Value {
        try self.enter();
        const table = hash.create(self.allocator) catch return error.OutOfMemory;
        var token = self.lexer.next();
        if (token.kind != .end_object) {
            while (true) {
                if (token.kind != .string) return self.unexpected(token);
                const name = try self.decode(token);
                const key: Value = if (self.options.symbolize_names) .{ .symbol = name } else .{ .string = name };
                const colon = self.lexer.next();
                if (colon.kind != .colon) return self.unexpected(colon);
                const item = try self.parseValue(self.lexer.next());
                _ = hash.set(table, self.allocator, key, item) catch return error.OutOfMemory;
                token = self.lexer.next();
                switch (token.kind) {
                    .end_object => break,
                    .comma => token = self.lexer.next(),
                    else => return self.unexpected(token),
                }
            }
        }
        self.depth -= 1;
        return .{ .hash = table };
    }

    fn parseArray(self: *Parser) ParseError!Value {
        try self.enter();
        const list = array.create(self.allocator) catch return error.OutOfMemory;
        var token = self.lexer.next();
        if (token.kind != .end_array) {
            while (true) {
                const item = try self.parseValue(token);
                list.append(self.allocator, item) catch return error.OutOfMemory;
                token = self.lexer.next();
                switch (token.kind) {
                    .end_array => break,
                    .comma => token = self.lexer.next(),
                    else => return self.unexpected(token),
                }
            }
        }
        self.depth -= 1;
        return .{ .array = list };
    }

    fn enter(self: *Parser) ParseError!void {
        self.depth += 1;
        if (self.options.max_nesting != 0 and self.depth > self.options.max_nesting) {
            self.failure.message = std.fmt.allocPrint(self.allocator, "nesting of {d} is too deep", .{self.depth}) catch return error.OutOfMemory;
            return error.NestingError;
        }
    }

    fn parseNumber(self: *Parser, text: []const u8) ParseError!Value {
        const is_float = std.mem.indexOfAny(u8, text, ".eE") != null;
        if (is_float) return .{ .float = std.fmt.parseFloat(f64, text) catch unreachable };
        if (std.fmt.parseInt(i64, text, 10)) |i| return .{ .integer = i } else |_| {}
        const big = self.allocator.create(value.BigInteger) catch return error.OutOfMemory;
        big.managed = std.math.big.int.Managed.init(self.allocator) catch return error.OutOfMemory;
        big.managed.setString(10, text) catch return error.OutOfMemory;
        return .{ .big_integer = big };
    }

    fn decode(self: *Parser, token: Token) ParseError![]const u8 {
        return decodeString(self.allocator, token.text[1 .. token.text.len - 1]) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidEscape => self.unexpected(token),
        };
    }

    fn unexpected(self: *Parser, token: Token) ParseError {
        const rest = self.lexer.source[token.start..];
        self.failure.message = if (token.kind == .eof)
            "unexpected end of input"
        else
            std.fmt.allocPrint(self.allocator, "unexpected token at '{s}'", .{rest[0..@min(rest.len, 32)]}) catch return error.OutOfMemory;
        return error.SyntaxError;
    }
};

/// Decode the backslash escapes in a string token's body (between its
/// quotes) into a fresh UTF-8 buffer. `\uXXXX` surrogate pairs combine into
/// one code point; a lone surrogate becomes U+FFFD.
pub fn decodeString(allocator: Allocator, body: []const u8) error{ OutOfMemory, InvalidEscape }![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    out.ensureTotalCapacity(allocator, body.len) catch return error.OutOfMemory;
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c != '\\') {
            out.appendAssumeCapacity(c);
            i += 1;
            continue;
        }
        if (i + 1 >= body.len) return error.InvalidEscape;
        const escaped: u8 = switch (body[i + 1]) {
            '"' => '"',
            '\\' => '\\',
            '/' => '/',
            'b' => 0x08,
            'f' => 0x0c,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'u' => {
                var code: u21 = try hex4(body, i + 2);
                i += 6;
                if (code >= 0xd800 and code < 0xdc00) {
                    // A high surrogate, which needs a low one after it.
                    const low: ?u21 = if (i + 1 < body.len and body[i] == '\\' and body[i + 1] == 'u') try hex4(body, i + 2) else null;
                    if (low != null and low.? >= 0xdc00 and low.? < 0xe000) {
                        code = 0x10000 + ((code - 0xd800) << 10) + (low.? - 0xdc00);
                        i += 6;
                    } else {
                        code = 0xfffd;
                    }
                } else if (code >= 0xdc00 and code < 0xe000) {
                    code = 0xfffd;
                }
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(code, &buf) catch unreachable;
                out.appendSlice(allocator, buf[0..len]) catch return error.OutOfMemory;
                continue;
            },
            else => return error.InvalidEscape,
        };
        out.append(allocator, escaped) catch return error.OutOfMemory;
        i += 2;
    }
    return out.toOwnedSlice(allocator) catch error.OutOfMemory;
}

fn hex4(body: []const u8, start: usize) error{InvalidEscape}!u21 {
    if (start + 4 > body.len) return error.InvalidEscape;
    return std.fmt.parseInt(u21, body[start .. start + 4], 16) catch error.InvalidEscape;
}

//------------------------------------------------------------------------------
// Generator
//------------------------------------------------------------------------------

/// Layout and limits for `Generator`, named after `JSON.generate`'s
/// options. The defaults give compact output.
pub const Format = struct {
    /// Repeated once per nesting level at the start of each line.
    indent: []const u8 = "",
    /// After each object key's `:`.
    space: []const u8 = "",
    /// After `{`, between members, and before `}`.
    object_nl: []const u8 = "",
    /// After `[`, between elements, and before `]`.
    array_nl: []const u8 = "",
    /// `0` for unlimited.
    max_nesting: usize = default_max_nesting,
    /// Write NaN and infinities (as `NaN`/`Infinity`/`-Infinity`) instead
    /// of failing.
    allow_nan: bool = false,

    /// `JSON.pretty_generate`'s layout.
    pub const pretty: Format = .{ .indent = "  ", .space = " ", .object_nl = "\n", .array_nl = "\n" };
};

/// What a `Generator`'s hook makes of a value that isn't plain JSON data.
pub const Conversion = union(enum) {
    /// Ready-made JSON text, written as is (a user `to_json`'s result).
    raw: []const u8,
    /// A plain value to serialize in its place (an object's `to_s`).
    value: Value,
};

/// Serializes runtime values as JSON to `writer`. Nil, booleans, numbers,
/// strings, symbols, arrays, and hashes are written directly; any other
/// value is first handed to `hooks.convert(val)` (returning a
/// `Conversion`), whose error set `Hooks.Error` the generator passes on.
/// Hash keys are written as strings: a String or Symbol by name, anything
/// else in `to_s` form.
pub fn Generator(comptime Hooks: type) type {
    return struct {
        const Self = @This();

        /// `GeneratorError` is `JSON::GeneratorError`: a NaN or infinite Float
        /// without `allow_nan`, or a String that isn't valid UTF-8.
        /// `NestingError` is too deep a structure.
        pub const Error = Hooks.Error || error{ WriteFailed, OutOfMemory, GeneratorError, NestingError };

        hooks: Hooks,
        writer: *std.Io.Writer,
        allocator: Allocator,
        format: Format = .{},
        depth: usize = 0,
        /// Why generation failed, on `GeneratorError` or `NestingError`.
        failure: []const u8 = "",

        /// Write `val` as JSON in the generator's format.
        pub fn write(self: *Self, val: Value) Error!void {
            switch (val) {
                .nil => try self.writer.writeAll("null"),
                .boolean => |b| try self.writer.writeAll(if (b) "true" else "false"),
                .integer => |i| try self.writer.print("{d}", .{i}),
                .big_integer => |big| {
                    const digits = big.managed.toString(self.allocator, 10, .lower) catch return error.OutOfMemory;
                    defer self.allocator.free(digits);
                    try self.writer.writeAll(digits);
                },
                .float => |f| try self.writeFloat(f),
                .string, .symbol => |s| try self.writeString(s),
                .array => |list| try self.writeArray(list.items),
                .hash => |table| try self.writeObject(table),
                else => switch (try self.hooks.convert(val)) {
                    .raw => |text| try self.writer.writeAll(text),
                    .value => |converted| try self.write(converted),
                },
            }
        }

        fn writeFloat(self: *Self, f: f64) Error!void {
            if (std.math.isFinite(f)) return writeRubyFloat(self.writer, f);
            const text = if (std.math.isNan(f)) "NaN" else if (f > 0) "Infinity" else "-Infinity";
            if (!self.format.allow_nan) {
                self.failure = std.fmt.allocPrint(self.allocator, "{s} not allowed in JSON", .{text}) catch return error.OutOfMemory;
                return error.GeneratorError;
            }
            try self.writer.writeAll(text);
        }

        fn writeString(self: *Self, s: []const u8) Error!void {
            if (!std.unicode.utf8ValidateSlice(s)) {
                self.failure = "source sequence is illegal/malformed utf-8";
                return error.GeneratorError;
            }
            try writeQuoted(self.writer, s);
        }

        fn writeArray(self: *Self, items: []const Value) Error!void {
            if (items.len == 0) return self.writer.writeAll("[]");
            try self.enter();
            try self.writer.writeAll("[");
            try self.writer.writeAll(self.format.array_nl);
            for (items, 0..) |item, i| {
                if (i > 0) {
                    try self.writer.writeAll(",");
                    try self.writer.writeAll(self.format.array_nl);
                }
                try self.writeIndent(self.depth);
                try self.write(item);
            }
            try self.leave(self.format.array_nl, "]");
        }

        fn writeObject(self: *Self, table: *value.Hash) Error!void {
            if (table.entries.count() == 0) return self.writer.writeAll("{}");
            try self.enter();
            try self.writer.writeAll("{");
            try self.writer.writeAll(self.format.object_nl);
            var it = table.entries.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) {
                    try self.writer.writeAll(",");
                    try self.writer.writeAll(self.format.object_nl);
                }
                first = false;
                try self.writeIndent(self.depth);
                try self.writeKey(hash.decodeKey(entry.key_ptr.*));
                try self.writer.writeAll(":");
                try self.writer.writeAll(self.format.space);
                try self.write(entry.value_ptr.*);
            }
            try self.leave(self.format.object_nl, "}");
        }

        fn writeKey(self: *Self, key: Value) Error!void {
            switch (key) {
                .string, .symbol => |s| try self.writeString(s),
                .nil => try self.writer.writeAll("\"\""),
                else => {
                    // Integers, floats, and booleans, in `to_s` form.
                    var out: std.Io.Writer.Allocating = .init(self.allocator);
                    defer out.deinit();
                    var key_gen: Self = .{ .hooks = self.hooks, .writer = &out.writer, .allocator = self.allocator, .format = .{ .allow_nan = true } };
                    key_gen.write(key) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
                    try writeQuoted(self.writer, out.written());
                },
            }
        }

        fn enter(self: *Self) Error!void {
            self.depth += 1;
            if (self.format.max_nesting != 0 and self.depth > self.format.max_nesting) {
                self.failure = std.fmt.allocPrint(self.allocator, "nesting of {d} is too deep", .{self.depth}) catch return error.OutOfMemory;
                return error.NestingError;
            }
        }

        fn leave(self: *Self, newline: []const u8, close: []const u8) Error!void {
            self.depth -= 1;
            try self.writer.writeAll(newline);
            try self.writeIndent(self.depth);
            try self.writer.writeAll(close);
        }

        fn writeIndent(self: *Self, levels: usize) Error!void {
            if (self.format.indent.len == 0) return;
            for (0..levels) |_| try self.writer.writeAll(self.format.indent);
        }
    };
}

/// Write `s` as a JSON string literal: quoted, with `"`, `\`, and control
/// characters escaped. Other bytes, including non-ASCII UTF-8, pass through.
pub fn writeQuoted(writer: *std.Io.Writer, s: []const u8) error{WriteFailed}!void {
    try writer.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const escape: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0x08 => "\\b",
            0x0c => "\\f",
            0...0x07, 0x0b, 0x0e...0x1f => "",
            else => null,
        };
        const text = escape orelse continue;
        try writer.writeAll(s[start..i]);
        if (text.len == 0) try writer.print("\\u{x:0>4}", .{c}) else try writer.writeAll(text);
        start = i + 1;
    }
    try writer.writeAll(s[start..]);
    try writer.writeByte('"');
}

/// Write a finite float the way Ruby's `Float#to_s` does: the shortest
/// digits that round-trip, always with a fractional part (`1.0`), and in
/// scientific notation (`1.0e+20`, `1.5e-07`) when the decimal point would
/// fall more than 16 places left or 4 places right of the digits.
pub fn writeRubyFloat(writer: *std.Io.Writer, f: f64) error{WriteFailed}!void {
    var buf: [64]u8 = undefined;
    // `{e}` gives the shortest round-trip digits as `[-]d[.ddd]e[-]x`.
    const sci = std.fmt.bufPrint(&buf, "{e}", .{f}) catch unreachable;
    const e_at = std.mem.indexOfScalar(u8, sci, 'e').?;
    const negative = sci[0] == '-';
    const mantissa = sci[@intFromBool(negative)..e_at];
    var digit_buf: [32]u8 = undefined;
    var digits_len: usize = 0;
    for (mantissa) |c| {
        if (c == '.') continue;
        digit_buf[digits_len] = c;
        digits_len += 1;
    }
    const digits = digit_buf[0..digits_len];
    const exponent = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable;
    // The decimal point sits `point` digits into `digits`.
    const point = exponent + 1;

    if (negative) try writer.writeByte('-');
    if (point > 16 or point < -3) {
        try writer.writeByte(digits[0]);
        try writer.writeByte('.');
        try writer.writeAll(if (digits.len > 1) digits[1..] else "0");
        try writer.print("e{c}{d:0>2}", .{ @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
    } else if (point <= 0) {
        try writer.writeAll("0.");
        for (0..@intCast(-point)) |_| try writer.writeByte('0');
        try writer.writeAll(digits);
    } else {
        const whole: usize = @intCast(point);
        if (whole >= digits.len) {
            try writer.writeAll(digits);
            for (0..whole - digits.len) |_| try writer.writeByte('0');
            try writer.writeAll(".0");
        } else {
            try writer.writeAll(digits[0..whole]);
            try writer.writeByte('.');
            try writer.writeAll(digits[whole..]);
        }
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

/// Hooks for tests: no non-JSON values are expected.
const NoHooks = struct {
    pub const Error = error{};
    pub fn convert(_: NoHooks, val: Value) Error!Conversion {
        return .{ .value = .{ .string = val.typeName() } };
    }
};

fn generateAlloc(allocator: Allocator, val: Value, format: Format) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    var gen: Generator(NoHooks) = .{ .hooks = .{}, .writer = &out.writer, .allocator = allocator, .format = format };
    try gen.write(val);
    return out.toOwnedSlice();
}

fn parseOk(allocator: Allocator, source: []const u8, options: ParseOptions) !Value {
    var failure: Failure = .{};
    return parse(allocator, source, options, &failure);
}

fn expectParseError(source: []const u8, expected: ParseError, message: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var failure: Failure = .{};
    try testing.expectError(expected, parse(arena.allocator(), source, .{}, &failure));
    try testing.expectEqualStrings(message, failure.message);
}

test "lexer: tokenizes punctuation, literals, strings, and numbers" {
    var lexer = Lexer.init(" {\"a\\\"b\": [-1.5e3, true, false, null]} ");
    const expected = [_]Token.Kind{ .begin_object, .string, .colon, .begin_array, .number, .comma, .true, .comma, .false, .comma, .null, .end_array, .end_object, .eof };
    for (expected) |kind| try testing.expectEqual(kind, lexer.next().kind);

    for ([_][]const u8{ "01", "1.", "-", "1e", ".5", "\"open", "\"a\nb\"", "nul", "nullx", "'a'" }) |bad| {
        var l = Lexer.init(bad);
        const token = l.next();
        try testing.expect(token.kind == .invalid or l.next().kind != .eof);
    }
}

test "parse: scalars, nesting, and symbol or string keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(@as(i64, -42), (try parseOk(a, " -42 ", .{})).integer);
    try testing.expectEqual(@as(f64, 2500), (try parseOk(a, "2.5e3", .{})).float);
    try testing.expect((try parseOk(a, "null", .{})) == .nil);
    try testing.expect((try parseOk(a, "true", .{})).boolean);

    const doc = try parseOk(a, "{\"a\": 1, \"b\": [2, 3.5, \"x\"], \"c\": {}}", .{});
    const b = (try hash.get(doc.hash, a, .{ .symbol = "b" })).?;
    try testing.expectEqual(@as(usize, 3), b.array.items.len);
    try testing.expectEqual(@as(f64, 3.5), b.array.items[1].float);
    try testing.expectEqualStrings("x", b.array.items[2].string);
    try testing.expect((try hash.get(doc.hash, a, .{ .string = "a" })) == null);

    const strings = try parseOk(a, "{\"a\": 1}", .{ .symbolize_names = false });
    try testing.expectEqual(@as(i64, 1), (try hash.get(strings.hash, a, .{ .string = "a" })).?.integer);

    const big = try parseOk(a, "123456789012345678901234567890", .{});
    const digits = try big.big_integer.managed.toString(a, 10, .lower);
    try testing.expectEqualStrings("123456789012345678901234567890", digits);
}

test "parse: string escapes and unicode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try parseOk(a, "\"q\\\"b\\\\s\\/n\\n\\t\\u00e9\\ud83d\\ude00\\ud83d\"", .{});
    try testing.expectEqualStrings("q\"b\\s/n\n\té😀\u{fffd}", s.string);
    try testing.expectEqualStrings("héllo", (try parseOk(a, "\"héllo\"", .{})).string);
}

test "parse: NaN and Infinity only with allow_nan" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try parseOk(a, "[NaN, Infinity, -Infinity]", .{ .allow_nan = true });
    try testing.expect(std.math.isNan(list.array.items[0].float));
    try testing.expectEqual(-std.math.inf(f64), list.array.items[2].float);
    try expectParseError("[NaN]", error.SyntaxError, "unexpected token at 'NaN]'");
}

test "parse: errors report the offending text" {
    try expectParseError("", error.SyntaxError, "unexpected end of input");
    try expectParseError("[1, 2", error.SyntaxError, "unexpected end of input");
    try expectParseError("[1,]", error.SyntaxError, "unexpected token at ']'");
    try expectParseError("{\"a\" 1}", error.SyntaxError, "unexpected token at '1}'");
    try expectParseError("{a: 1}", error.SyntaxError, "unexpected token at 'a: 1}'");
    try expectParseError("[1] x", error.SyntaxError, "unexpected token at 'x'");
    try expectParseError("\"\\x\"", error.SyntaxError, "unexpected token at '\"\\x\"'");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var failure: Failure = .{};
    try testing.expectError(error.NestingError, parse(arena.allocator(), "[[[1]]]", .{ .max_nesting = 2 }, &failure));
    try testing.expectEqualStrings("nesting of 3 is too deep", failure.message);
    _ = try parse(arena.allocator(), "[[[1]]]", .{ .max_nesting = 0 }, &failure);
}

test "generate: compact and pretty layouts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parseOk(a, "{\"a\": 1, \"b\": [2, 3], \"c\": {}, \"d\": [], \"e\": null}", .{});
    try testing.expectEqualStrings("{\"a\":1,\"b\":[2,3],\"c\":{},\"d\":[],\"e\":null}", try generateAlloc(a, doc, .{}));
    try testing.expectEqualStrings(
        \\{
        \\  "a": 1,
        \\  "b": [
        \\    2,
        \\    3
        \\  ],
        \\  "c": {},
        \\  "d": [],
        \\  "e": null
        \\}
    , try generateAlloc(a, doc, Format.pretty));
}

test "generate: strings, keys, and floats" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\u0001é/\"", try generateAlloc(a, .{ .string = "a\"b\\c\n\x01é/" }, .{}));
    try testing.expectEqualStrings("\"sym\"", try generateAlloc(a, .{ .symbol = "sym" }, .{}));

    const table = try hash.create(a);
    _ = try hash.set(table, a, .{ .integer = 1 }, .{ .boolean = true });
    _ = try hash.set(table, a, .{ .float = 1.5 }, .{ .nil = {} });
    _ = try hash.set(table, a, .{ .nil = {} }, .{ .integer = 0 });
    try testing.expectEqualStrings("{\"1\":true,\"1.5\":null,\"\":0}", try generateAlloc(a, .{ .hash = table }, .{}));

    const cases = [_]struct { f64, []const u8 }{
        .{ 1.0, "1.0" },      .{ -0.0, "-0.0" },      .{ 0.1, "0.1" },        .{ 123.456, "123.456" },
        .{ 1e20, "1.0e+20" }, .{ 1.5e-7, "1.5e-07" }, .{ 0.0001, "0.0001" },  .{ 1e15, "1000000000000000.0" },
        .{ 1e16, "1.0e+16" }, .{ 2.5e-5, "2.5e-05" }, .{ 1e100, "1.0e+100" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try generateAlloc(a, .{ .float = case[0] }, .{}));
}

test "generate: NaN, invalid UTF-8, and nesting fail" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    var gen: Generator(NoHooks) = .{ .hooks = .{}, .writer = &out.writer, .allocator = a };
    try testing.expectError(error.GeneratorError, gen.write(.{ .float = std.math.nan(f64) }));
    try testing.expectEqualStrings("NaN not allowed in JSON", gen.failure);
    try testing.expectError(error.GeneratorError, gen.write(.{ .string = "\xff" }));
    try testing.expectEqualStrings("-Infinity", try generateAlloc(a, .{ .float = -std.math.inf(f64) }, .{ .allow_nan = true }));

    // A self-containing array.
    const list = try array.create(a);
    try list.append(a, .{ .array = list });
    gen = .{ .hooks = .{}, .writer = &out.writer, .allocator = a };
    try testing.expectError(error.NestingError, gen.write(.{ .array = list }));
    try testing.expectEqualStrings("nesting of 101 is too deep", gen.failure);
}

test "round trip: generate then parse gives an equal document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "{\"name\":\"Fola\",\"version\":1.0,\"tags\":[\"fast\",\"ruby-like\"],\"meta\":{\"stars\":-3,\"ok\":true,\"none\":null}}";
    const doc = try parseOk(a, source, .{});
    try testing.expectEqualStrings(source, try generateAlloc(a, doc, .{}));
    const again = try parseOk(a, try generateAlloc(a, doc, Format.pretty), .{});
    try testing.expectEqualStrings(source, try generateAlloc(a, again, .{}));
}
