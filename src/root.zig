//! By convention, root.zig is the root source file when making a package.
const std = @import("std");

/// C bindings for the Prism Ruby parser.
pub const prism = @import("compiler/prism.zig");

/// Fola Abstract Syntax Tree definitions.
pub const ast = @import("compiler/ast.zig");

/// Prism-to-Fola AST translator.
pub const translator = @import("compiler/translator.zig");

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
