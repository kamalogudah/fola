//! What `require` and `load` accept, shared by the tree-walker (`eval.zig`)
//! and the bytecode VM (`vm.zig`), so both load the same files the same way.

const std = @import("std");

/// The standard libraries whose classes are builtin, which `require`
/// accepts without reading a file when no file on `$LOAD_PATH` shadows
/// them.
pub const builtin_features = [_][]const u8{ "folaspec", "fileutils", "net/http", "net/https", "pathname", "socket", "tempfile", "time", "date", "tmpdir", "uri", "json", "dbm", "sdbm", "pstore", "marshal", "sqlite3", "redis", "ffi", "wasi", "js", "profile", "benchmark", "etc", "fola/web", "fola/db", "fola/cli", "fola/jobs", "fola/logger", "fola/telemetry", "fola/metrics", "fola/health", "fola/sandbox", "fola/crypto", "securerandom", "fola/i18n", "i18n" };

/// The source extensions `require` tries, in order, on a feature named
/// without one. (The tree-walker also tries the native extension suffix.)
pub const source_extensions = [_][]const u8{ ".fola", ".rb" };

/// Whether `feature` names a builtin library, with or without `.rb`.
pub fn isBuiltinFeature(feature: []const u8) bool {
    return builtinName(feature) != null;
}

/// The builtin library `feature` names (without a `.rb`), or `null`.
pub fn builtinName(feature: []const u8) ?[]const u8 {
    const bare = if (std.mem.endsWith(u8, feature, ".rb")) feature[0 .. feature.len - 3] else feature;
    for (builtin_features) |name| {
        if (std.mem.eql(u8, bare, name)) return name;
    }
    return null;
}

test "builtin libraries are recognised with or without .rb" {
    try std.testing.expect(isBuiltinFeature("json"));
    try std.testing.expect(isBuiltinFeature("json.rb"));
    try std.testing.expect(!isBuiltinFeature("nokogiri"));
}
