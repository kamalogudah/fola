const ext = @import("fola_ext");

fn add(args: [*]const i64, count: usize, result: *i64) callconv(.c) c_int {
    if (count != 2) return 1;
    const sum = @addWithOverflow(args[0], args[1]);
    if (sum[1] != 0) return 2;
    result.* = sum[0];
    return 0;
}

const methods = [_]ext.Method{.{ .name = "add", .arity = 2, .call = add }};
const descriptor: ext.Extension = .{
    .version = ext.abi_version,
    .name = "NativeMath",
    .methods = &methods,
    .method_count = methods.len,
};

export fn fola_ext_init(version: u32) callconv(.c) ?*const ext.Extension {
    return if (version == ext.abi_version) &descriptor else null;
}
