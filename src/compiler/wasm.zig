//! WebAssembly binary emission for `fola build --target wasm32-wasi`.
//!
//! A Fola program compiles to a standalone `.wasm` module by bundling it
//! into a copy of the WASI runtime (`fola-wasi.wasm`, the interpreter built
//! for `wasm32-wasi`). The runtime exports two placeholder functions,
//!
//!   fola_payload_size() -> i32        ;; returns 0
//!   fola_payload_copy(dst: i32)       ;; does nothing
//!
//! which it calls at startup to find an embedded program. Bundling:
//!
//!   1. appends the program as a new *passive* data segment, which
//!      instantiation leaves alone (so it can't collide with the runtime's
//!      static data or heap),
//!   2. emits new bodies for the two placeholders — `i32.const <len>`, and
//!      `memory.init <segment>` followed by `data.drop <segment>` — so the
//!      runtime copies the program into memory it allocated itself,
//!   3. adds or updates the `datacount` section `memory.init` requires, and
//!   4. records what it embedded in a `fola.bundle` custom section.
//!
//! Function, type and segment indices all stay put, so no other code in the
//! runtime changes. The output runs on any host with WASI preview 1 and the
//! (standard, on by default everywhere) bulk-memory feature: wasmtime,
//! wasmer, WasmEdge, Node's `node:wasi`, or a browser WASI shim.
//!
//! Payload layout (little endian): `"FOLA"`, `u32` format version, `u32`
//! script-name length, the name, then the source to the end.

const std = @import("std");

pub const magic = "\x00asm";
pub const version = [4]u8{ 1, 0, 0, 0 };

pub const payload_magic = "FOLA";
pub const payload_version: u32 = 1;

/// Section ids (WebAssembly core spec, 5.5.2).
pub const SectionId = enum(u8) {
    custom = 0,
    type = 1,
    import = 2,
    function = 3,
    table = 4,
    memory = 5,
    global = 6,
    @"export" = 7,
    start = 8,
    element = 9,
    code = 10,
    data = 11,
    data_count = 12,
    tag = 13,
    _,
};

/// Opcodes the bundler emits.
pub const Op = struct {
    pub const end: u8 = 0x0b;
    pub const local_get: u8 = 0x20;
    pub const i32_const: u8 = 0x41;
    /// Prefix of the bulk-memory (`0xfc`) instructions.
    pub const misc_prefix: u8 = 0xfc;
    pub const memory_init: u32 = 8;
    pub const data_drop: u32 = 9;
};

pub const ValType = enum(u8) { i32 = 0x7f, i64 = 0x7e, f32 = 0x7d, f64 = 0x7c, _ };

pub const Error = error{
    OutOfMemory,
    /// Not a WebAssembly binary, or a truncated/garbled one.
    InvalidModule,
    /// A runtime without the payload hooks (not built from `wasm_main.zig`).
    NotAFolaRuntime,
    /// The runtime already carries a program.
    AlreadyBundled,
    /// The program is larger than a 32-bit memory can hold.
    PayloadTooLarge,
};

//------------------------------------------------------------------------------
// LEB128
//------------------------------------------------------------------------------

pub fn writeUleb(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) error{OutOfMemory}!void {
    var v = value;
    while (true) {
        const byte: u8 = @truncate(v & 0x7f);
        v >>= 7;
        if (v == 0) return list.append(allocator, byte);
        try list.append(allocator, byte | 0x80);
    }
}

pub fn writeSleb(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: i64) error{OutOfMemory}!void {
    var v = value;
    while (true) {
        const byte: u8 = @truncate(@as(u64, @bitCast(v)) & 0x7f);
        v >>= 7;
        const done = (v == 0 and byte & 0x40 == 0) or (v == -1 and byte & 0x40 != 0);
        if (done) return list.append(allocator, byte);
        try list.append(allocator, byte | 0x80);
    }
}

/// A cursor over a binary, decoding the encodings the module format uses.
pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn eof(r: *const Reader) bool {
        return r.pos >= r.bytes.len;
    }

    pub fn byte(r: *Reader) Error!u8 {
        if (r.pos >= r.bytes.len) return error.InvalidModule;
        defer r.pos += 1;
        return r.bytes[r.pos];
    }

    pub fn take(r: *Reader, len: usize) Error![]const u8 {
        if (len > r.bytes.len - r.pos) return error.InvalidModule;
        defer r.pos += len;
        return r.bytes[r.pos..][0..len];
    }

    pub fn uleb(r: *Reader, comptime T: type) Error!T {
        var result: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const b = try r.byte();
            if (shift >= 64) return error.InvalidModule;
            result |= @as(u64, b & 0x7f) << @intCast(shift);
            if (b & 0x80 == 0) break;
            shift += 7;
        }
        return std.math.cast(T, result) orelse error.InvalidModule;
    }

    pub fn sleb(r: *Reader, comptime T: type) Error!T {
        var result: i64 = 0;
        var shift: u7 = 0;
        var b: u8 = 0;
        while (true) {
            b = try r.byte();
            if (shift >= 64) return error.InvalidModule;
            result |= @as(i64, b & 0x7f) << @intCast(shift);
            shift += 7;
            if (b & 0x80 == 0) break;
        }
        if (shift < 64 and b & 0x40 != 0) result |= @as(i64, -1) << @intCast(shift);
        return std.math.cast(T, result) orelse error.InvalidModule;
    }

    pub fn name(r: *Reader) Error![]const u8 {
        return r.take(try r.uleb(u32));
    }

    /// Skip a constant expression (an init or offset), through its `end`.
    pub fn skipConstExpr(r: *Reader) Error!void {
        while (true) {
            const op = try r.byte();
            switch (op) {
                Op.end => return,
                0x41 => _ = try r.sleb(i32), // i32.const
                0x42 => _ = try r.sleb(i64), // i64.const
                0x43 => _ = try r.take(4), // f32.const
                0x44 => _ = try r.take(8), // f64.const
                0x23, 0xd2 => _ = try r.uleb(u32), // global.get, ref.func
                0xd0 => _ = try r.byte(), // ref.null
                0x6a, 0x6b, 0x6c, 0x7c, 0x7d, 0x7e => {}, // extended-const arithmetic
                else => return error.InvalidModule,
            }
        }
    }
};

//------------------------------------------------------------------------------
// Module structure
//------------------------------------------------------------------------------

pub const Section = struct {
    id: SectionId,
    /// The section's contents, after its id and size.
    body: []const u8,

    /// A custom section's name.
    pub fn customName(s: Section) Error![]const u8 {
        var r: Reader = .{ .bytes = s.body };
        return r.name();
    }
};

/// The sections of a binary module, in order, borrowing from its bytes.
pub const Module = struct {
    sections: std.ArrayList(Section) = .empty,

    pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) Error!Module {
        if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], magic) or !std.mem.eql(u8, bytes[4..8], &version)) return error.InvalidModule;
        var module: Module = .{};
        errdefer module.deinit(allocator);
        var r: Reader = .{ .bytes = bytes, .pos = 8 };
        while (!r.eof()) {
            const id: SectionId = @enumFromInt(try r.byte());
            const size = try r.uleb(u32);
            try module.sections.append(allocator, .{ .id = id, .body = try r.take(size) });
        }
        return module;
    }

    pub fn deinit(m: *Module, allocator: std.mem.Allocator) void {
        m.sections.deinit(allocator);
    }

    pub fn find(m: *const Module, id: SectionId) ?usize {
        for (m.sections.items, 0..) |s, i| if (s.id == id) return i;
        return null;
    }

    pub fn findCustom(m: *const Module, wanted: []const u8) ?usize {
        for (m.sections.items, 0..) |s, i| {
            if (s.id == .custom and std.mem.eql(u8, s.customName() catch continue, wanted)) return i;
        }
        return null;
    }

    /// How many functions the module imports; defined functions are
    /// numbered after them.
    pub fn importedFunctionCount(m: *const Module) Error!u32 {
        const i = m.find(.import) orelse return 0;
        var r: Reader = .{ .bytes = m.sections.items[i].body };
        var count: u32 = 0;
        const n = try r.uleb(u32);
        for (0..n) |_| {
            _ = try r.name();
            _ = try r.name();
            switch (try r.byte()) {
                0x00 => {
                    _ = try r.uleb(u32);
                    count += 1;
                },
                0x01 => { // table: reftype, limits
                    _ = try r.byte();
                    try skipLimits(&r);
                },
                0x02 => try skipLimits(&r), // memory
                0x03 => _ = try r.take(2), // global: valtype, mutability
                0x04 => { // tag
                    _ = try r.byte();
                    _ = try r.uleb(u32);
                },
                else => return error.InvalidModule,
            }
        }
        return count;
    }

    /// The function index `name` is exported as.
    pub fn exportedFunction(m: *const Module, wanted: []const u8) Error!?u32 {
        const i = m.find(.@"export") orelse return null;
        var r: Reader = .{ .bytes = m.sections.items[i].body };
        const n = try r.uleb(u32);
        for (0..n) |_| {
            const name = try r.name();
            const kind = try r.byte();
            const index = try r.uleb(u32);
            if (kind == 0x00 and std.mem.eql(u8, name, wanted)) return index;
        }
        return null;
    }

    /// The parameter and result types of function `index`.
    pub fn functionType(m: *const Module, allocator: std.mem.Allocator, index: u32) Error!FuncType {
        const imported = try m.importedFunctionCount();
        if (index < imported) return error.InvalidModule;
        const fi = m.find(.function) orelse return error.InvalidModule;
        var fr: Reader = .{ .bytes = m.sections.items[fi].body };
        const defined = try fr.uleb(u32);
        if (index - imported >= defined) return error.InvalidModule;
        var type_index: u32 = 0;
        for (0..index - imported + 1) |_| type_index = try fr.uleb(u32);

        const ti = m.find(.type) orelse return error.InvalidModule;
        var tr: Reader = .{ .bytes = m.sections.items[ti].body };
        const types = try tr.uleb(u32);
        if (type_index >= types) return error.InvalidModule;
        for (0..type_index + 1) |k| {
            if (try tr.byte() != 0x60) return error.InvalidModule;
            const params = try tr.take(try tr.uleb(u32));
            const results = try tr.take(try tr.uleb(u32));
            if (k == type_index) return .{
                .params = try allocator.dupe(u8, params),
                .results = try allocator.dupe(u8, results),
            };
        }
        unreachable;
    }

    pub fn dataSegmentCount(m: *const Module) Error!u32 {
        const i = m.find(.data) orelse return 0;
        var r: Reader = .{ .bytes = m.sections.items[i].body };
        return r.uleb(u32);
    }

    /// Serialize the module as parsed.
    pub fn write(m: *const Module, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        try out.appendSlice(allocator, magic);
        try out.appendSlice(allocator, &version);
        for (m.sections.items) |s| try writeSection(out, allocator, s.id, s.body);
    }
};

pub const FuncType = struct {
    params: []const u8,
    results: []const u8,

    pub fn deinit(t: FuncType, allocator: std.mem.Allocator) void {
        allocator.free(t.params);
        allocator.free(t.results);
    }

    pub fn is(t: FuncType, params: []const ValType, results: []const ValType) bool {
        return std.mem.eql(u8, t.params, @ptrCast(params)) and std.mem.eql(u8, t.results, @ptrCast(results));
    }
};

fn skipLimits(r: *Reader) Error!void {
    const flags = try r.byte();
    const wide = flags & 0x04 != 0;
    if (wide) _ = try r.uleb(u64) else _ = try r.uleb(u32);
    if (flags & 0x01 != 0) {
        if (wide) _ = try r.uleb(u64) else _ = try r.uleb(u32);
    }
}

pub fn writeSection(out: *std.ArrayList(u8), allocator: std.mem.Allocator, id: SectionId, body: []const u8) error{OutOfMemory}!void {
    try out.append(allocator, @intFromEnum(id));
    try writeUleb(out, allocator, body.len);
    try out.appendSlice(allocator, body);
}

//------------------------------------------------------------------------------
// Function bodies
//------------------------------------------------------------------------------

/// Builds one function body: its local declarations, then instructions.
pub const CodeWriter = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    /// Start a body declaring no locals beyond the parameters.
    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!CodeWriter {
        var w: CodeWriter = .{ .allocator = allocator };
        try writeUleb(&w.bytes, allocator, 0);
        return w;
    }

    pub fn deinit(w: *CodeWriter) void {
        w.bytes.deinit(w.allocator);
    }

    pub fn i32Const(w: *CodeWriter, v: i32) error{OutOfMemory}!void {
        try w.bytes.append(w.allocator, Op.i32_const);
        try writeSleb(&w.bytes, w.allocator, v);
    }

    pub fn localGet(w: *CodeWriter, index: u32) error{OutOfMemory}!void {
        try w.bytes.append(w.allocator, Op.local_get);
        try writeUleb(&w.bytes, w.allocator, index);
    }

    /// `memory.init segment` on memory 0: pops dest, source offset, length.
    pub fn memoryInit(w: *CodeWriter, segment: u32) error{OutOfMemory}!void {
        try w.bytes.append(w.allocator, Op.misc_prefix);
        try writeUleb(&w.bytes, w.allocator, Op.memory_init);
        try writeUleb(&w.bytes, w.allocator, segment);
        try w.bytes.append(w.allocator, 0x00);
    }

    pub fn dataDrop(w: *CodeWriter, segment: u32) error{OutOfMemory}!void {
        try w.bytes.append(w.allocator, Op.misc_prefix);
        try writeUleb(&w.bytes, w.allocator, Op.data_drop);
        try writeUleb(&w.bytes, w.allocator, segment);
    }

    pub fn end(w: *CodeWriter) error{OutOfMemory}![]u8 {
        try w.bytes.append(w.allocator, Op.end);
        return w.bytes.toOwnedSlice(w.allocator);
    }
};

//------------------------------------------------------------------------------
// Bundling
//------------------------------------------------------------------------------

pub const size_hook = "fola_payload_size";
pub const copy_hook = "fola_payload_copy";
pub const bundle_section = "fola.bundle";

/// The payload `bundle` embeds for `source` named `name`.
pub fn encodePayload(allocator: std.mem.Allocator, name: []const u8, source: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, payload_magic);
    try out.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, payload_version)));
    try out.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(name.len))));
    try out.appendSlice(allocator, name);
    try out.appendSlice(allocator, source);
    return out.toOwnedSlice(allocator);
}

pub const Payload = struct { name: []const u8, source: []const u8 };

/// Split a payload into the script name and source, borrowing from it.
pub fn decodePayload(bytes: []const u8) error{InvalidPayload}!Payload {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], payload_magic)) return error.InvalidPayload;
    if (std.mem.readInt(u32, bytes[4..8], .little) != payload_version) return error.InvalidPayload;
    const name_len = std.mem.readInt(u32, bytes[8..12], .little);
    if (name_len > bytes.len - 12) return error.InvalidPayload;
    return .{ .name = bytes[12..][0..name_len], .source = bytes[12 + name_len ..] };
}

/// A standalone module running `source` (named `name`, for messages and
/// `$0`), from the WASI runtime binary `runtime`.
pub fn bundle(allocator: std.mem.Allocator, runtime: []const u8, name: []const u8, source: []const u8) Error![]u8 {
    var module = try Module.parse(allocator, runtime);
    defer module.deinit(allocator);
    if (module.findCustom(bundle_section) != null) return error.AlreadyBundled;

    const payload = try encodePayload(allocator, name, source);
    defer allocator.free(payload);
    const len = std.math.cast(i32, payload.len) orelse return error.PayloadTooLarge;

    // The hooks must exist with the signatures the runtime calls them with.
    const size_fn = try module.exportedFunction(size_hook) orelse return error.NotAFolaRuntime;
    const copy_fn = try module.exportedFunction(copy_hook) orelse return error.NotAFolaRuntime;
    {
        const t = try module.functionType(allocator, size_fn);
        defer t.deinit(allocator);
        if (!t.is(&.{}, &.{.i32})) return error.NotAFolaRuntime;
    }
    {
        const t = try module.functionType(allocator, copy_fn);
        defer t.deinit(allocator);
        if (!t.is(&.{.i32}, &.{})) return error.NotAFolaRuntime;
    }

    const segment = try module.dataSegmentCount();

    // fola_payload_size: i32.const len
    var size_body = try CodeWriter.init(allocator);
    defer size_body.deinit();
    try size_body.i32Const(len);
    const size_code = try size_body.end();
    defer allocator.free(size_code);

    // fola_payload_copy(dst): memory.init segment (dst, 0, len); data.drop segment
    var copy_body = try CodeWriter.init(allocator);
    defer copy_body.deinit();
    try copy_body.localGet(0);
    try copy_body.i32Const(0);
    try copy_body.i32Const(len);
    try copy_body.memoryInit(segment);
    try copy_body.dataDrop(segment);
    const copy_code = try copy_body.end();
    defer allocator.free(copy_code);

    // New code section, with the two bodies swapped in.
    const imported = try module.importedFunctionCount();
    const code_index = module.find(.code) orelse return error.InvalidModule;
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(allocator);
    {
        var r: Reader = .{ .bytes = module.sections.items[code_index].body };
        const count = try r.uleb(u32);
        try writeUleb(&code, allocator, count);
        for (0..count) |k| {
            const body = try r.take(try r.uleb(u32));
            const func: u32 = imported + @as(u32, @intCast(k));
            const replacement: []const u8 = if (func == size_fn) size_code else if (func == copy_fn) copy_code else body;
            try writeUleb(&code, allocator, replacement.len);
            try code.appendSlice(allocator, replacement);
        }
        if (!r.eof()) return error.InvalidModule;
    }

    // Data section plus one passive segment holding the payload.
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(allocator);
    try writeUleb(&data, allocator, segment + 1);
    if (module.find(.data)) |i| {
        var r: Reader = .{ .bytes = module.sections.items[i].body };
        _ = try r.uleb(u32);
        try data.appendSlice(allocator, r.bytes[r.pos..]);
    }
    try data.append(allocator, 0x01); // passive
    try writeUleb(&data, allocator, payload.len);
    try data.appendSlice(allocator, payload);

    var data_count: std.ArrayList(u8) = .empty;
    defer data_count.deinit(allocator);
    try writeUleb(&data_count, allocator, segment + 1);

    var info: std.ArrayList(u8) = .empty;
    defer info.deinit(allocator);
    try writeUleb(&info, allocator, bundle_section.len);
    try info.appendSlice(allocator, bundle_section);
    try info.print(allocator, "{{\"format\":{d},\"script\":{f},\"bytes\":{d}}}", .{ payload_version, std.json.fmt(name, .{}), source.len });

    // Reassemble. Known sections must stay in order: datacount goes right
    // before code, and the data section right after it.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, magic);
    try out.appendSlice(allocator, &version);
    var wrote_data = false;
    for (module.sections.items) |s| {
        switch (s.id) {
            .data_count => {}, // rewritten before the code section
            .code => {
                try writeSection(&out, allocator, .data_count, data_count.items);
                try writeSection(&out, allocator, .code, code.items);
                if (module.find(.data) == null) {
                    try writeSection(&out, allocator, .data, data.items);
                    wrote_data = true;
                }
            },
            .data => {
                try writeSection(&out, allocator, .data, data.items);
                wrote_data = true;
            },
            else => try writeSection(&out, allocator, s.id, s.body),
        }
    }
    if (!wrote_data) return error.InvalidModule;
    try writeSection(&out, allocator, .custom, info.items);
    return out.toOwnedSlice(allocator);
}

/// The `fola.bundle` metadata of a bundled module (a JSON object), or
/// `null` for a bare runtime.
pub fn bundleInfo(allocator: std.mem.Allocator, bytes: []const u8) Error!?[]const u8 {
    var module = try Module.parse(allocator, bytes);
    defer module.deinit(allocator);
    const i = module.findCustom(bundle_section) orelse return null;
    var r: Reader = .{ .bytes = module.sections.items[i].body };
    _ = try r.name();
    const start = r.pos;
    // Locate the slice within `bytes` so it outlives `module`.
    const body = module.sections.items[i].body;
    const offset = @intFromPtr(body.ptr) - @intFromPtr(bytes.ptr);
    return bytes[offset + start .. offset + body.len];
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "wasm: LEB128 round trips" {
    const gpa = testing.allocator;
    const unsigned = [_]u64{ 0, 1, 127, 128, 255, 300, 16384, 0xffff_ffff, std.math.maxInt(u64) };
    for (unsigned) |v| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try writeUleb(&buf, gpa, v);
        var r: Reader = .{ .bytes = buf.items };
        try testing.expectEqual(v, try r.uleb(u64));
        try testing.expect(r.eof());
    }
    const signed = [_]i64{ 0, 1, -1, 63, 64, -64, -65, 1_000_000, -1_000_000, std.math.minInt(i64), std.math.maxInt(i64) };
    for (signed) |v| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try writeSleb(&buf, gpa, v);
        var r: Reader = .{ .bytes = buf.items };
        try testing.expectEqual(v, try r.sleb(i64));
        try testing.expect(r.eof());
    }
    // Spec examples: 624485 and -123456.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try writeUleb(&buf, gpa, 624485);
    try testing.expectEqualSlices(u8, &.{ 0xe5, 0x8e, 0x26 }, buf.items);
    buf.clearRetainingCapacity();
    try writeSleb(&buf, gpa, -123456);
    try testing.expectEqualSlices(u8, &.{ 0xc0, 0xbb, 0x78 }, buf.items);
}

test "wasm: payload round trips" {
    const gpa = testing.allocator;
    const bytes = try encodePayload(gpa, "app.fola", "puts 1\n");
    defer gpa.free(bytes);
    const p = try decodePayload(bytes);
    try testing.expectEqualStrings("app.fola", p.name);
    try testing.expectEqualStrings("puts 1\n", p.source);
    try testing.expectError(error.InvalidPayload, decodePayload("FOLA"));
    try testing.expectError(error.InvalidPayload, decodePayload("NOPE\x01\x00\x00\x00\x00\x00\x00\x00"));
}

/// A tiny module shaped like the runtime: imports one function, exports
/// the two hooks plus `main`, and has one active data segment.
fn testRuntime(allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, magic);
    try out.appendSlice(allocator, &version);
    // types: 0 = () -> i32, 1 = (i32) -> ()
    try writeSection(&out, allocator, .type, &.{ 2, 0x60, 0, 1, 0x7f, 0x60, 1, 0x7f, 0 });
    // import "env" "f" : type 1
    try writeSection(&out, allocator, .import, &.{ 1, 3, 'e', 'n', 'v', 1, 'f', 0x00, 1 });
    // functions 1 (size), 2 (copy), 3 (main)
    try writeSection(&out, allocator, .function, &.{ 3, 0, 1, 0 });
    try writeSection(&out, allocator, .memory, &.{ 1, 0x00, 1 });
    try writeSection(&out, allocator, .@"export", &.{
        3,
        17, 'f', 'o', 'l', 'a', '_', 'p', 'a', 'y', 'l', 'o', 'a', 'd', '_', 's', 'i', 'z', 'e', 0x00, 1,
        17, 'f', 'o', 'l', 'a', '_', 'p', 'a', 'y', 'l', 'o', 'a', 'd', '_', 'c', 'o', 'p', 'y', 0x00, 2,
        4,  'm', 'a', 'i', 'n', 0x00, 3,
    });
    try writeSection(&out, allocator, .code, &.{
        3,
        4, 0, 0x41, 0, 0x0b, // i32.const 0
        2, 0, 0x0b, // nothing
        4, 0, 0x41, 7, 0x0b, // i32.const 7
    });
    try writeSection(&out, allocator, .data, &.{ 1, 0x00, 0x41, 16, 0x0b, 2, 'h', 'i' });
    return out.toOwnedSlice(allocator);
}

test "wasm: bundle rewrites the hooks and appends a passive segment" {
    const gpa = testing.allocator;
    const runtime = try testRuntime(gpa);
    defer gpa.free(runtime);
    try testing.expectEqual(@as(?[]const u8, null), try bundleInfo(gpa, runtime));

    const out = try bundle(gpa, runtime, "app.fola", "puts 42\n");
    defer gpa.free(out);

    var m = try Module.parse(gpa, out);
    defer m.deinit(gpa);
    try testing.expectEqual(@as(u32, 2), try m.dataSegmentCount());

    // datacount sits right before code, and says 2.
    const dc = m.find(.data_count).?;
    try testing.expectEqual(SectionId.code, m.sections.items[dc + 1].id);
    try testing.expectEqualSlices(u8, &.{2}, m.sections.items[dc].body);

    const payload = try encodePayload(gpa, "app.fola", "puts 42\n");
    defer gpa.free(payload);
    var r: Reader = .{ .bytes = m.sections.items[m.find(.code).?].body };
    try testing.expectEqual(@as(u32, 3), try r.uleb(u32));
    // size: locals 0, i32.const len, end
    const size_body = try r.take(try r.uleb(u32));
    var expect: std.ArrayList(u8) = .empty;
    defer expect.deinit(gpa);
    try expect.appendSlice(gpa, &.{ 0, 0x41 });
    try writeSleb(&expect, gpa, @intCast(payload.len));
    try expect.append(gpa, 0x0b);
    try testing.expectEqualSlices(u8, expect.items, size_body);
    // copy: local.get 0, i32.const 0, i32.const len, memory.init 1 0, data.drop 1, end
    const copy_body = try r.take(try r.uleb(u32));
    expect.clearRetainingCapacity();
    try expect.appendSlice(gpa, &.{ 0, 0x20, 0, 0x41, 0, 0x41 });
    try writeSleb(&expect, gpa, @intCast(payload.len));
    try expect.appendSlice(gpa, &.{ 0xfc, 8, 1, 0, 0xfc, 9, 1, 0x0b });
    try testing.expectEqualSlices(u8, expect.items, copy_body);
    // main is untouched.
    try testing.expectEqualSlices(u8, &.{ 0, 0x41, 7, 0x0b }, try r.take(try r.uleb(u32)));

    // The original active segment survives, followed by the payload.
    var d: Reader = .{ .bytes = m.sections.items[m.find(.data).?].body };
    _ = try d.uleb(u32);
    try testing.expectEqual(@as(u8, 0x00), try d.byte());
    try d.skipConstExpr();
    try testing.expectEqualStrings("hi", try d.name());
    try testing.expectEqual(@as(u8, 0x01), try d.byte());
    try testing.expectEqualSlices(u8, payload, try d.name());

    const info = (try bundleInfo(gpa, out)).?;
    try testing.expectEqualStrings("{\"format\":1,\"script\":\"app.fola\",\"bytes\":8}", info);
    try testing.expectError(error.AlreadyBundled, bundle(gpa, out, "x", ""));
}

test "wasm: bundle rejects modules without the hooks" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, magic);
    try out.appendSlice(gpa, &version);
    try testing.expectError(error.NotAFolaRuntime, bundle(gpa, out.items, "a", ""));
    try testing.expectError(error.InvalidModule, bundle(gpa, "not wasm", "a", ""));
}
