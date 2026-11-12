//! Standalone test entry point for `vm.zig`.
//!
//! `vm.zig` relatively imports `../compiler/compiler.zig` (for `Chunk`), so
//! its own dedicated test module cannot be rooted at `src/vm/vm.zig`
//! directly — that would make `src/vm/` the module's boundary and the `..`
//! would reach outside it. Rooting here, at `src/`, keeps both `src/vm/`
//! and `src/compiler/` inside the module's boundary.

test {
    _ = @import("vm/vm.zig");
    _ = @import("vm/vm_e2e_test.zig");
    _ = @import("vm/gc.zig");
    _ = @import("vm/inline_cache.zig");
    _ = @import("vm/args.zig");
    _ = @import("vm/builtins.zig");
}
