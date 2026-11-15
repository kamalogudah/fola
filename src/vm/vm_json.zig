//! `JSON` on the bytecode VM: `JSON.parse`, `JSON.generate` and
//! `JSON.pretty_generate`, the `JSON::*Error` classes (`vm.zig`'s
//! `builtin_classes`), and `#to_json` on any value, as the tree-walker
//! does them (`evalJsonClassCall` in `eval.zig`). The lexer, parser and
//! generator are shared (`json.zig`).

const std = @import("std");
const value = @import("value");
const vm_mod = @import("vm.zig");
const json = @import("json.zig");
const hash_mod = @import("hash.zig");
const builtins = @import("builtins.zig");

const VM = vm_mod.VM;
const Error = vm_mod.Error;
const Value = value.Value;

const Method = enum { parse, generate, pretty_generate, JSONError, ParserError, NestingError, GeneratorError, to_json };

/// Run `receiver.method_name` if it is `JSON`'s, or `to_json`. The call's
/// arguments are on the stack after `receiver_idx`; on `true` they and the
/// receiver have been replaced by the result.
pub fn call(vm: *VM, receiver: Value, method_name: []const u8, receiver_idx: usize) Error!bool {
    const method = std.meta.stringToEnum(Method, method_name) orelse return false;
    const is_json = receiver == .class and receiver.class.is_builtin and std.mem.eql(u8, receiver.class.name, "JSON");
    if (method == .to_json) {
        if (is_json or vm.hasUserMethod(receiver, "to_json")) return false;
    } else if (!is_json) return false;

    var buffer: [8]Value = undefined;
    const on_stack = vm.stack.items.items[receiver_idx + 1 ..];
    if (on_stack.len > buffer.len) return error.ArgumentError;
    const args = buffer[0..on_stack.len];
    @memcpy(args, on_stack);

    const result: Value = switch (method) {
        .JSONError, .ParserError, .NestingError, .GeneratorError => blk: {
            if (args.len != 0) return error.ArityMismatch;
            break :blk .{ .class = try vm.builtinClass(switch (method) {
                .JSONError => "JSON::JSONError",
                .ParserError => "JSON::ParserError",
                .NestingError => "JSON::NestingError",
                else => "JSON::GeneratorError",
            }) };
        },
        .parse => blk: {
            if (args.len < 1 or args.len > 2) return error.ArityMismatch;
            var options: json.ParseOptions = .{};
            if (args.len == 2) if (try optionsTable(args[1])) |table| {
                if (try option(vm, table, "symbolize_names")) |v| options.symbolize_names = v.isTruthy();
                if (try option(vm, table, "max_nesting")) |v| options.max_nesting = try maxNesting(v);
                if (try option(vm, table, "allow_nan")) |v| options.allow_nan = v.isTruthy();
            };
            var failure: json.Failure = .{};
            break :blk json.parse(vm.allocator, try stringArg(args[0]), options, &failure) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.SyntaxError => return raise(vm, "JSON::ParserError", failure.message),
                error.NestingError => return raise(vm, "JSON::NestingError", failure.message),
            };
        },
        .generate, .pretty_generate => blk: {
            if (args.len < 1 or args.len > 2) return error.ArityMismatch;
            const base: json.Format = if (method == .pretty_generate) json.Format.pretty else .{};
            const format = try layout(vm, base, if (args.len == 2) args[1] else .{ .nil = {} });
            break :blk .{ .string = try generate(vm, args[0], format) };
        },
        .to_json => blk: {
            if (args.len > 1) return error.ArityMismatch;
            const format = try layout(vm, .{}, if (args.len == 1) args[0] else .{ .nil = {} });
            break :blk .{ .string = try generate(vm, receiver, format) };
        },
    };
    vm.stack.items.shrinkRetainingCapacity(receiver_idx);
    try vm.stack.push(vm.allocator, result);
    return true;
}

fn raise(vm: *VM, class_name: []const u8, message: []const u8) Error {
    const class = try vm.builtinClass(class_name);
    vm.unwinding = try vm.newException(class, .{ .string = try vm.internString(message) });
    return error.Unwind;
}

fn stringArg(v: Value) Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => error.TypeMismatch,
    };
}

fn optionsTable(opts: Value) Error!?*value.Hash {
    return switch (opts) {
        .hash => |table| table,
        .nil => null,
        else => error.TypeMismatch,
    };
}

fn option(vm: *VM, table: *value.Hash, name: []const u8) Error!?Value {
    return hash_mod.get(table, vm.allocator, .{ .symbol = name }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.TypeMismatch;
}

fn maxNesting(v: Value) Error!usize {
    if (!v.isTruthy()) return 0;
    return switch (v) {
        .integer => |i| std.math.cast(usize, i) orelse error.ArgumentError,
        else => error.TypeMismatch,
    };
}

fn layout(vm: *VM, base: json.Format, opts: Value) Error!json.Format {
    var format = base;
    const table = try optionsTable(opts) orelse return format;
    inline for (.{ "indent", "space", "object_nl", "array_nl" }) |name| {
        if (try option(vm, table, name)) |v| @field(format, name) = try stringArg(v);
    }
    if (try option(vm, table, "max_nesting")) |v| format.max_nesting = try maxNesting(v);
    if (try option(vm, table, "allow_nan")) |v| format.allow_nan = v.isTruthy();
    return format;
}

fn generate(vm: *VM, val: Value, format: json.Format) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(vm.allocator);
    defer out.deinit();
    var generator: json.Generator(Hooks) = .{
        .hooks = .{ .vm = vm },
        .writer = &out.writer,
        .allocator = vm.allocator,
        .format = format,
    };
    generator.write(val) catch |err| return switch (err) {
        error.GeneratorError => raise(vm, "JSON::GeneratorError", generator.failure),
        error.NestingError => raise(vm, "JSON::NestingError", generator.failure),
        error.WriteFailed => error.OutOfMemory,
        else => |e| e,
    };
    return vm.internString(out.written());
}

/// How objects that aren't plain JSON data are written: through their
/// own `to_json`, else `to_s`.
const Hooks = struct {
    vm: *VM,

    pub const Error = vm_mod.Error;

    pub fn convert(self: Hooks, val: Value) vm_mod.Error!json.Conversion {
        const vm = self.vm;
        if (val == .object) {
            if (try vm.callMethodNamed(val, "to_json", &.{})) |text| return .{ .raw = try stringArg(text) };
            if (try vm.callMethodNamed(val, "to_s", &.{})) |text| return .{ .value = .{ .string = try stringArg(text) } };
        }
        const text = builtins.format.allocPrint(vm.allocator, val, .to_s, vm_mod.VMContext.format_hooks) catch return error.OutOfMemory;
        defer vm.allocator.free(text);
        return .{ .value = .{ .string = try vm.internString(text) } };
    }
};
