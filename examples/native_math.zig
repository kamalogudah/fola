//! ABI v2 example: checked integer addition and floating-point fast math.
const ext = @import("fola_ext");
fn fail(ctx: *const ext.Context, name: []const u8, message: []const u8) c_int {
    ctx.raise(ctx.data, .{ .data = name.ptr, .len = name.len }, .{ .data = message.ptr, .len = message.len });
    return 1;
}
fn add(ctx: *const ext.Context, _: ext.Value, args: [*]const ext.Value, _: usize, result: *ext.Value) callconv(.c) c_int {
    if (args[0].tag != .integer or args[1].tag != .integer) return fail(ctx, "TypeError", "add expects Integer arguments");
    const sum = @addWithOverflow(args[0].payload.integer, args[1].payload.integer);
    if (sum[1] != 0) return fail(ctx, "RuntimeError", "integer addition overflow");
    result.* = ext.Value.integer(sum[0]);
    return 0;
}
fn number(v: ext.Value) ?f64 {
    return switch (v.tag) {
        .integer => @floatFromInt(v.payload.integer),
        .float => v.payload.float,
        else => null,
    };
}
fn sqrt(ctx: *const ext.Context, _: ext.Value, args: [*]const ext.Value, _: usize, result: *ext.Value) callconv(.c) c_int {
    const n = number(args[0]) orelse return fail(ctx, "TypeError", "sqrt expects a number");
    if (n < 0) return fail(ctx, "ArgumentError", "sqrt expects a nonnegative number");
    result.* = ext.Value.float(@sqrt(n));
    return 0;
}
fn dot(ctx: *const ext.Context, _: ext.Value, args: [*]const ext.Value, _: usize, result: *ext.Value) callconv(.c) c_int {
    if (args[0].tag != .array or args[1].tag != .array) return fail(ctx, "TypeError", "dot expects two Arrays");
    const a = args[0].payload.array;
    const b = args[1].payload.array;
    if (a.len != b.len) return fail(ctx, "ArgumentError", "vectors must have equal lengths");
    var sum: f64 = 0;
    for (0..a.len) |i| {
        const x = number(a.data.?[i]) orelse return fail(ctx, "TypeError", "vector entries must be numbers");
        const y = number(b.data.?[i]) orelse return fail(ctx, "TypeError", "vector entries must be numbers");
        sum += x * y;
    }
    result.* = ext.Value.float(sum);
    return 0;
}
const methods = [_]ext.Method{
    .{ .name = "add", .arity = 2, .call = add },
    .{ .name = "sqrt", .arity = 1, .call = sqrt },
    .{ .name = "dot", .arity = 2, .call = dot },
};
const descriptor: ext.Extension = .{ .version = ext.abi_version, .name = "NativeMath", .methods = &methods, .method_count = methods.len };
export fn fola_ext_init(version: u32) callconv(.c) ?*const ext.Extension {
    return if (version == ext.abi_version) &descriptor else null;
}
