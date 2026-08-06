//! By convention, root.zig is the root source file when making a package.
const std = @import("std");

/// C bindings for the Prism Ruby parser.
pub const prism = @import("compiler/prism.zig");

/// Fola Abstract Syntax Tree definitions.
pub const ast = @import("ast");

/// Prism-to-Fola AST translator.
pub const translator = @import("compiler/translator.zig");

/// Runtime value system for the tree-walking interpreter.
pub const value = @import("vm/value.zig");

/// Environment/scope management for the tree-walking interpreter.
pub const env = @import("vm/env.zig");

/// Tree-walking evaluator for the Fola AST.
pub const eval = @import("vm/eval.zig");

/// Basic math helper (placeholder from scaffold).
pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

//------------------------------------------------------------------------------
// Re-exported tests
//------------------------------------------------------------------------------

test "basic add functionality" {
    try std.testing.expect(add(3, 7) == 10);
}
