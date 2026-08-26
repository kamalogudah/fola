//! Standalone test entry point for `vm/bench_e2e.zig`.
//!
//! Same reasoning as `vm_test_entry.zig`: `bench_e2e.zig` relatively imports
//! `../compiler/compiler.zig` and friends, so it can't be rooted directly at
//! `src/vm/`. Kept as its own entry point (rather than folded into
//! `vm_test_entry.zig`) so its build module can set `.optimize = optimize`
//! and its run step can live on a separate opt-in `bench` step instead of
//! the default `test` step -- see `build.zig`.

test {
    _ = @import("vm/bench_e2e.zig");
}
