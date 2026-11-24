//! Zig C bindings for the Prism Ruby parser.
//!
//! Prism is a parser for the Ruby programming language, written in C99.
//! This module provides the minimal FFI surface needed to parse Ruby source
//! into a Prism AST, inspect diagnostics, and clean up resources.
//!
//! The vendored Prism (see vendor/prism) uses an arena allocator: every AST
//! node and diagnostic lives in the caller-owned `pm_arena_t` (or the parser's
//! internal metadata arena), so there is no per-node free — all AST memory is
//! released at once by `pm_arena_free()`. For reference, the historical C API
//! names map onto this module as follows:
//!
//!   - `pm_parser_init()`        -> bound here (low-level); prefer `pm_parser_new()`
//!   - `pm_parser_parse()`       -> `pm_parse()`
//!   - `pm_node_destroy()`       -> removed in arena-based Prism; see `nodeDestroy()`
//!   - `pm_diagnostic_id_human()` -> renamed upstream; see `pm_diagnostic_type()`
//!   - `pm_node_id()`            -> struct field; see `nodeId()`
//!
//! References:
//!   - https://github.com/ruby/prism
//!   - vendor/prism/include/prism.h

const std = @import("std");

//------------------------------------------------------------------------------
// Opaque C types
//------------------------------------------------------------------------------

/// Arena allocator used for all AST-lifetime allocations.
pub const pm_arena_t = opaque {};

/// The Prism parser state.
pub const pm_parser_t = opaque {};

/// Parsing options (encoding, command-line flags, etc.).
pub const pm_options_t = opaque {};
pub const pm_options_scope_t = opaque {};

/// A diagnostic (error or warning) generated during parsing.
pub const pm_diagnostic_t = opaque {};

//------------------------------------------------------------------------------
// Concrete C types
//------------------------------------------------------------------------------

/// A byte range within the source file.
pub const pm_location_t = extern struct {
    /// Byte offset from the start of the source.
    start: u32,
    /// Byte length of the range.
    length: u32,
};

/// The base node struct embedded as the first member of every AST node.
pub const pm_node_t = extern struct {
    /// Node discriminant (maps to `pm_node_type`).
    type: pm_node_type_t,
    /// Node flags.
    flags: pm_node_flags_t,
    /// Deterministic unique identifier for this node.
    node_id: u32,
    /// Source location.
    location: pm_location_t,
};

/// Node type discriminant (maps to `enum pm_node_type` in C).
pub const pm_node_type_t = u16;

/// Common Prism node type constants (from `enum pm_node_type` in ast.h).
pub const PM_BREAK_NODE: pm_node_type_t = 17;
pub const PM_NEXT_NODE: pm_node_type_t = 107;
pub const PM_REDO_NODE: pm_node_type_t = 125;
pub const PM_MULTI_WRITE_NODE: pm_node_type_t = 106;
pub const PM_MULTI_TARGET_NODE: pm_node_type_t = 105;
pub const PM_IMPLICIT_REST_NODE: pm_node_type_t = 71;
pub const PM_INSTANCE_VARIABLE_TARGET_NODE: pm_node_type_t = 81;
pub const PM_GLOBAL_VARIABLE_TARGET_NODE: pm_node_type_t = 64;
pub const PM_CLASS_VARIABLE_TARGET_NODE: pm_node_type_t = 31;
pub const PM_INDEX_TARGET_NODE: pm_node_type_t = 76;
pub const PM_CALL_TARGET_NODE: pm_node_type_t = 22;
pub const PM_LOCAL_VARIABLE_OR_WRITE_NODE: pm_node_type_t = 96;
pub const PM_LOCAL_VARIABLE_AND_WRITE_NODE: pm_node_type_t = 94;
pub const PM_INSTANCE_VARIABLE_OR_WRITE_NODE: pm_node_type_t = 79;
pub const PM_INSTANCE_VARIABLE_AND_WRITE_NODE: pm_node_type_t = 77;
pub const PM_GLOBAL_VARIABLE_OR_WRITE_NODE: pm_node_type_t = 62;
pub const PM_GLOBAL_VARIABLE_AND_WRITE_NODE: pm_node_type_t = 60;
pub const PM_INDEX_OPERATOR_WRITE_NODE: pm_node_type_t = 74;
pub const PM_INDEX_OR_WRITE_NODE: pm_node_type_t = 75;
pub const PM_INDEX_AND_WRITE_NODE: pm_node_type_t = 73;
pub const PM_CALL_OPERATOR_WRITE_NODE: pm_node_type_t = 20;
pub const PM_CALL_OR_WRITE_NODE: pm_node_type_t = 21;
pub const PM_CALL_AND_WRITE_NODE: pm_node_type_t = 18;
/// `PM_WHILE_NODE`/`PM_UNTIL_NODE` flag for `begin ... end while cond`,
/// whose body runs once before the condition is first checked.
pub const PM_LOOP_FLAGS_BEGIN_MODIFIER: pm_node_flags_t = 4;
pub const PM_PROGRAM_NODE: pm_node_type_t = 122;
pub const PM_STATEMENTS_NODE: pm_node_type_t = 141;
pub const PM_INTEGER_NODE: pm_node_type_t = 83;
pub const PM_FLOAT_NODE: pm_node_type_t = 55;
pub const PM_RANGE_NODE: pm_node_type_t = 123;
pub const PM_PARENTHESES_NODE: pm_node_type_t = 117;
pub const PM_STRING_NODE: pm_node_type_t = 142;
pub const PM_INTERPOLATED_STRING_NODE: pm_node_type_t = 86;
pub const PM_EMBEDDED_STATEMENTS_NODE: pm_node_type_t = 48;
pub const PM_EMBEDDED_VARIABLE_NODE: pm_node_type_t = 49;
pub const PM_REGULAR_EXPRESSION_NODE: pm_node_type_t = 126;
pub const PM_INTERPOLATED_REGULAR_EXPRESSION_NODE: pm_node_type_t = 85;
pub const PM_MATCH_WRITE_NODE: pm_node_type_t = 103;
pub const PM_SYMBOL_NODE: pm_node_type_t = 144;
pub const PM_ARRAY_NODE: pm_node_type_t = 6;
pub const PM_HASH_NODE: pm_node_type_t = 66;
pub const PM_KEYWORD_HASH_NODE: pm_node_type_t = 91;
pub const PM_TRUE_NODE: pm_node_type_t = 145;
pub const PM_FALSE_NODE: pm_node_type_t = 52;
pub const PM_NIL_NODE: pm_node_type_t = 108;
pub const PM_LOCAL_VARIABLE_READ_NODE: pm_node_type_t = 97;
pub const PM_LOCAL_VARIABLE_WRITE_NODE: pm_node_type_t = 99;
pub const PM_INSTANCE_VARIABLE_READ_NODE: pm_node_type_t = 80;
pub const PM_INSTANCE_VARIABLE_WRITE_NODE: pm_node_type_t = 82;
pub const PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE: pm_node_type_t = 95;
pub const PM_INSTANCE_VARIABLE_OPERATOR_WRITE_NODE: pm_node_type_t = 78;
pub const PM_BLOCK_ARGUMENT_NODE: pm_node_type_t = 12;
pub const PM_CLASS_VARIABLE_READ_NODE: pm_node_type_t = 30;
pub const PM_CLASS_VARIABLE_WRITE_NODE: pm_node_type_t = 32;
pub const PM_CLASS_VARIABLE_OPERATOR_WRITE_NODE: pm_node_type_t = 28;
pub const PM_CONSTANT_WRITE_NODE: pm_node_type_t = 44;
pub const PM_GLOBAL_VARIABLE_OPERATOR_WRITE_NODE: pm_node_type_t = 61;
pub const PM_GLOBAL_VARIABLE_READ_NODE: pm_node_type_t = 63;
pub const PM_GLOBAL_VARIABLE_WRITE_NODE: pm_node_type_t = 65;
pub const PM_CONSTANT_READ_NODE: pm_node_type_t = 42;
pub const PM_CONSTANT_PATH_NODE: pm_node_type_t = 37;
pub const PM_SELF_NODE: pm_node_type_t = 134;
pub const PM_SOURCE_FILE_NODE: pm_node_type_t = 138;
pub const PM_SOURCE_LINE_NODE: pm_node_type_t = 139;
pub const PM_DEF_NODE: pm_node_type_t = 45;
pub const PM_DEFINED_NODE: pm_node_type_t = 46;
pub const PM_FORWARDING_SUPER_NODE: pm_node_type_t = 59;
pub const PM_CLASS_NODE: pm_node_type_t = 26;
pub const PM_SINGLETON_CLASS_NODE: pm_node_type_t = 136;
pub const PM_MODULE_NODE: pm_node_type_t = 104;
pub const PM_CALL_NODE: pm_node_type_t = 19;
pub const PM_BLOCK_NODE: pm_node_type_t = 14;
pub const PM_LAMBDA_NODE: pm_node_type_t = 93;
pub const PM_RETURN_NODE: pm_node_type_t = 133;
pub const PM_SUPER_NODE: pm_node_type_t = 143;
pub const PM_YIELD_NODE: pm_node_type_t = 152;
pub const PM_IF_NODE: pm_node_type_t = 68;
pub const PM_UNLESS_NODE: pm_node_type_t = 147;
pub const PM_WHILE_NODE: pm_node_type_t = 150;
pub const PM_UNTIL_NODE: pm_node_type_t = 148;
pub const PM_FOR_NODE: pm_node_type_t = 56;
pub const PM_CASE_NODE: pm_node_type_t = 25;
pub const PM_CASE_MATCH_NODE: pm_node_type_t = 24;
pub const PM_IN_NODE: pm_node_type_t = 72;
pub const PM_ARRAY_PATTERN_NODE: pm_node_type_t = 7;
pub const PM_ASSOC_NODE: pm_node_type_t = 8;
pub const PM_FIND_PATTERN_NODE: pm_node_type_t = 53;
pub const PM_HASH_PATTERN_NODE: pm_node_type_t = 67;
pub const PM_IMPLICIT_NODE: pm_node_type_t = 70;
pub const PM_SPLAT_NODE: pm_node_type_t = 140;
pub const PM_ALTERNATION_PATTERN_NODE: pm_node_type_t = 3;
pub const PM_ASSOC_SPLAT_NODE: pm_node_type_t = 9;
pub const PM_CAPTURE_PATTERN_NODE: pm_node_type_t = 23;
pub const PM_MATCH_PREDICATE_NODE: pm_node_type_t = 101;
pub const PM_MATCH_REQUIRED_NODE: pm_node_type_t = 102;
pub const PM_NO_KEYWORDS_PARAMETER_NODE: pm_node_type_t = 110;
pub const PM_PINNED_EXPRESSION_NODE: pm_node_type_t = 118;
pub const PM_PINNED_VARIABLE_NODE: pm_node_type_t = 119;
pub const PM_LOCAL_VARIABLE_TARGET_NODE: pm_node_type_t = 98;
pub const PM_WHEN_NODE: pm_node_type_t = 149;
pub const PM_AND_NODE: pm_node_type_t = 4;
pub const PM_OR_NODE: pm_node_type_t = 115;
pub const PM_BEGIN_NODE: pm_node_type_t = 11;
pub const PM_RESCUE_NODE: pm_node_type_t = 130;
pub const PM_ENSURE_NODE: pm_node_type_t = 50;
pub const PM_RETRY_NODE: pm_node_type_t = 132;
pub const PM_ASSIGNMENT_NODE: pm_node_type_t = 5; // Actually PM_ARGUMENTS_NODE? No, there's no generic assignment node.
pub const PM_ELSE_NODE: pm_node_type_t = 47;
pub const PM_PARAMETERS_NODE: pm_node_type_t = 116;
pub const PM_REQUIRED_PARAMETER_NODE: pm_node_type_t = 128;
pub const PM_OPTIONAL_PARAMETER_NODE: pm_node_type_t = 114;
pub const PM_REST_PARAMETER_NODE: pm_node_type_t = 131;
pub const PM_KEYWORD_REST_PARAMETER_NODE: pm_node_type_t = 92;
pub const PM_REQUIRED_KEYWORD_PARAMETER_NODE: pm_node_type_t = 127;
pub const PM_OPTIONAL_KEYWORD_PARAMETER_NODE: pm_node_type_t = 113;
pub const PM_BLOCK_PARAMETER_NODE: pm_node_type_t = 15;
pub const PM_BLOCK_PARAMETERS_NODE: pm_node_type_t = 16;

/// Node flags bitfield.
pub const pm_node_flags_t = u16;

// Common node flags
pub const PM_NODE_FLAG_NEWLINE: pm_node_flags_t = 0x1;
pub const PM_NODE_FLAG_STATIC_LITERAL: pm_node_flags_t = 0x2;

/// A growable list of `*pm_node_t`.
pub const pm_node_list_t = extern struct {
    size: usize,
    capacity: usize,
    nodes: ?[*]*pm_node_t,
};

/// A growable list of constant IDs (used for locals in ProgramNode, etc.).
pub const pm_constant_id_list_t = extern struct {
    size: usize,
    capacity: usize,
    ids: ?[*]pm_constant_id_t,
};

/// A constant ID (reference into the constant pool).
pub const pm_constant_id_t = u32;

/// ConstantPathWriteNode (`A::B = v`); the `||=` / `&&=` forms share the
/// layout, and the operator-write form adds `binary_operator` after `value`.
pub const pm_constant_path_write_node_t = extern struct {
    base: pm_node_t,
    target: *pm_constant_path_node_t,
    operator_loc: pm_location_t,
    value: *pm_node_t,
};

pub const PM_CONSTANT_PATH_AND_WRITE_NODE: pm_node_type_t = 36;
pub const PM_CONSTANT_PATH_OPERATOR_WRITE_NODE: pm_node_type_t = 38;
pub const PM_CONSTANT_PATH_OR_WRITE_NODE: pm_node_type_t = 39;
pub const PM_CONSTANT_PATH_WRITE_NODE: pm_node_type_t = 41;

/// RescueModifierNode (`expr rescue fallback`).
pub const pm_rescue_modifier_node_t = extern struct {
    base: pm_node_t,
    expression: *pm_node_t,
    keyword_loc: pm_location_t,
    rescue_expression: *pm_node_t,
};

/// AliasMethodNode (`alias new old`); both names are symbol nodes.
pub const pm_alias_method_node_t = extern struct {
    base: pm_node_t,
    new_name: *pm_node_t,
    old_name: *pm_node_t,
    keyword_loc: pm_location_t,
};

pub const PM_ALIAS_METHOD_NODE: pm_node_type_t = 2;
pub const PM_RESCUE_MODIFIER_NODE: pm_node_type_t = 129;

pub const pm_constant_path_node_t = extern struct {
    base: pm_node_t,
    parent: ?*pm_node_t,
    name: pm_constant_id_t,
    delimiter_loc: pm_location_t,
    name_loc: pm_location_t,
};

/// ProgramNode — the root of every parse tree.
pub const pm_program_node_t = extern struct {
    base: pm_node_t,
    locals: pm_constant_id_list_t,
    statements: ?*pm_statements_node_t,
};

/// StatementsNode — a sequence of statements in a scope.
pub const pm_statements_node_t = extern struct {
    base: pm_node_t,
    body: pm_node_list_t,
};

/// An arbitrary-sized integer (from prism/integer.h). If `length == 0`, the
/// value fits in a `u32` and lives in `value`.
pub const pm_integer_t = extern struct {
    /// Number of allocated words; 0 when the value fits into `value`.
    length: usize,
    /// Heap words for big integers; null when `length == 0`.
    values: ?[*]u32,
    /// Embedded value for small integers.
    value: u32,
    /// Whether the integer is negative.
    negative: bool,
};

/// IntegerNode — an integer literal.
pub const pm_integer_node_t = extern struct {
    base: pm_node_t,
    value: pm_integer_t,
};

/// A generic string type Prism uses for unescaped content (stringy.h).
/// Ownership (`type`) doesn't matter to us: the backing memory outlives the
/// arena the node was allocated in, so we only ever read `source`/`length`.
pub const pm_string_t = extern struct {
    source: ?[*]const u8,
    length: usize,
    type: c_uint, // PM_STRING_CONSTANT | PM_STRING_SHARED | PM_STRING_OWNED
};

/// FloatNode — a floating-point literal.
pub const pm_float_node_t = extern struct {
    base: pm_node_t,
    value: f64,
};

pub const pm_range_node_t = extern struct {
    base: pm_node_t,
    left: ?*pm_node_t,
    right: ?*pm_node_t,
    operator_loc: pm_location_t,
};

pub const pm_parentheses_node_t = extern struct {
    base: pm_node_t,
    body: ?*pm_node_t,
    opening_loc: pm_location_t,
    closing_loc: pm_location_t,
};

/// StringNode — a string literal.
pub const pm_string_node_t = extern struct {
    base: pm_node_t,
    opening_loc: pm_location_t,
    content_loc: pm_location_t,
    closing_loc: pm_location_t,
    unescaped: pm_string_t,
};

/// InterpolatedStringNode — `"a#{b}c"`: `parts` are string, embedded
/// statements and embedded variable nodes.
pub const pm_interpolated_string_node_t = extern struct {
    base: pm_node_t,
    opening_loc: pm_location_t,
    parts: pm_node_list_t,
    closing_loc: pm_location_t,
};

/// EmbeddedStatementsNode — the `#{...}` of an interpolated string.
pub const pm_embedded_statements_node_t = extern struct {
    base: pm_node_t,
    opening_loc: pm_location_t,
    statements: ?*pm_statements_node_t,
    closing_loc: pm_location_t,
};

/// EmbeddedVariableNode — the `#@x` of an interpolated string.
pub const pm_embedded_variable_node_t = extern struct {
    base: pm_node_t,
    operator_loc: pm_location_t,
    variable: *pm_node_t,
};

pub const pm_regular_expression_node_t = extern struct {
    base: pm_node_t,
    opening_loc: pm_location_t,
    content_loc: pm_location_t,
    closing_loc: pm_location_t,
    unescaped: pm_string_t,
};

pub const pm_match_write_node_t = extern struct {
    base: pm_node_t,
    call: *pm_node_t,
    targets: pm_node_list_t,
};

/// SymbolNode — a symbol literal.
pub const pm_symbol_node_t = extern struct {
    base: pm_node_t,
    opening_loc: pm_location_t,
    value_loc: pm_location_t,
    closing_loc: pm_location_t,
    unescaped: pm_string_t,
};

/// TrueNode — the `true` literal. No extra fields.
pub const pm_true_node_t = extern struct { base: pm_node_t };

/// FalseNode — the `false` literal. No extra fields.
pub const pm_false_node_t = extern struct { base: pm_node_t };

/// NilNode — the `nil` literal. No extra fields.
pub const pm_nil_node_t = extern struct { base: pm_node_t };

/// LocalVariableReadNode — a read of a local variable.
pub const pm_local_variable_read_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    depth: u32,
};

/// ArgumentsNode — the arguments of a method call.
pub const pm_arguments_node_t = extern struct {
    base: pm_node_t,
    arguments: pm_node_list_t,
};

/// LocalVariableWriteNode — an assignment to a local variable.
pub const pm_local_variable_write_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    depth: u32,
    name_loc: pm_location_t,
    value: *pm_node_t,
    operator_loc: pm_location_t,
};

/// LocalVariableOperatorWriteNode — a compound assignment to a local
/// variable (`x += 1`).
pub const pm_local_variable_operator_write_node_t = extern struct {
    base: pm_node_t,
    name_loc: pm_location_t,
    binary_operator_loc: pm_location_t,
    value: *pm_node_t,
    name: pm_constant_id_t,
    binary_operator: pm_constant_id_t,
    depth: u32,
};

/// InstanceVariableOperatorWriteNode — a compound assignment to an instance
/// variable (`@x += 1`).
pub const pm_instance_variable_operator_write_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    binary_operator_loc: pm_location_t,
    value: *pm_node_t,
    binary_operator: pm_constant_id_t,
};

/// GlobalVariableOperatorWriteNode — a compound assignment to a global
/// variable (`$x += 1`).
pub const pm_global_variable_operator_write_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    binary_operator_loc: pm_location_t,
    value: *pm_node_t,
    binary_operator: pm_constant_id_t,
};

/// ClassVariableOperatorWriteNode (`@@n += 1`) shares
/// GlobalVariableOperatorWriteNode's layout.
pub const pm_class_variable_operator_write_node_t = pm_global_variable_operator_write_node_t;

/// BlockArgumentNode — a block passed as an argument (`map(&:to_s)`).
pub const pm_block_argument_node_t = extern struct {
    base: pm_node_t,
    expression: ?*pm_node_t,
    operator_loc: pm_location_t,
};

/// CallNode — a method call. Binary operators like `1 + 2` are represented
/// as a call to `:+` on the receiver (the historical `PM_BINARY_NODE` was
/// removed upstream in favor of this).
pub const pm_call_node_t = extern struct {
    base: pm_node_t,
    receiver: ?*pm_node_t,
    call_operator_loc: pm_location_t,
    name: pm_constant_id_t,
    message_loc: pm_location_t,
    opening_loc: pm_location_t,
    arguments: ?*pm_arguments_node_t,
    closing_loc: pm_location_t,
    equal_loc: pm_location_t,
    block: ?*pm_node_t,
};

/// IfNode — an `if`/`elsif`/`end` conditional. `subsequent` is either a
/// nested `pm_if_node_t` (for `elsif`) or a `pm_else_node_t` (for `else`).
pub const pm_if_node_t = extern struct {
    base: pm_node_t,
    if_keyword_loc: pm_location_t,
    predicate: *pm_node_t,
    then_keyword_loc: pm_location_t,
    statements: ?*pm_statements_node_t,
    subsequent: ?*pm_node_t,
    end_keyword_loc: pm_location_t,
};

/// ElseNode — the `else` clause of an `if`/`unless`/`case`.
pub const pm_else_node_t = extern struct {
    base: pm_node_t,
    else_keyword_loc: pm_location_t,
    statements: ?*pm_statements_node_t,
    end_keyword_loc: pm_location_t,
};

/// WhileNode — a `while` loop.
pub const pm_while_node_t = extern struct {
    base: pm_node_t,
    keyword_loc: pm_location_t,
    do_keyword_loc: pm_location_t,
    closing_loc: pm_location_t,
    predicate: *pm_node_t,
    statements: ?*pm_statements_node_t,
};

/// UntilNode — an `until` loop (translated as a negated WhileNode).
pub const pm_until_node_t = extern struct {
    base: pm_node_t,
    keyword_loc: pm_location_t,
    do_keyword_loc: pm_location_t,
    closing_loc: pm_location_t,
    predicate: *pm_node_t,
    statements: ?*pm_statements_node_t,
};

/// ParametersNode — the parameter list of a method/block definition.
pub const pm_parameters_node_t = extern struct {
    base: pm_node_t,
    requireds: pm_node_list_t,
    optionals: pm_node_list_t,
    rest: ?*pm_node_t,
    posts: pm_node_list_t,
    keywords: pm_node_list_t,
    keyword_rest: ?*pm_node_t,
    block: ?*pm_node_t,
};

/// DefNode — a method definition.
pub const pm_def_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    receiver: ?*pm_node_t,
    parameters: ?*pm_parameters_node_t,
    body: ?*pm_node_t,
    locals: pm_constant_id_list_t,
    def_keyword_loc: pm_location_t,
    operator_loc: pm_location_t,
    lparen_loc: pm_location_t,
    rparen_loc: pm_location_t,
    equal_loc: pm_location_t,
    end_keyword_loc: pm_location_t,
};

pub const pm_forwarding_super_node_t = extern struct {
    base: pm_node_t,
    keyword_loc: pm_location_t,
    block: ?*pm_block_node_t,
};

pub const pm_super_node_t = extern struct {
    base: pm_node_t,
    keyword_loc: pm_location_t,
    lparen_loc: pm_location_t,
    arguments: ?*pm_arguments_node_t,
    rparen_loc: pm_location_t,
    block: ?*pm_node_t,
};

/// RequiredParameterNode — a plain required positional parameter (`def a(b)`).
pub const pm_required_parameter_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
};

/// OptionalParameterNode — a positional parameter with a default (`def a(b = 1)`).
pub const pm_optional_parameter_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    operator_loc: pm_location_t,
    value: *pm_node_t,
};

/// RestParameterNode — a splat parameter (`def a(*b)`).
pub const pm_rest_parameter_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    operator_loc: pm_location_t,
};

/// KeywordRestParameterNode — a double-splat parameter (`def a(**b)`).
pub const pm_keyword_rest_parameter_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    operator_loc: pm_location_t,
};

/// RequiredKeywordParameterNode — a required keyword parameter (`def a(b:)`).
pub const pm_required_keyword_parameter_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
};

/// OptionalKeywordParameterNode — a keyword parameter with a default (`def a(b: 1)`).
pub const pm_optional_keyword_parameter_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    value: *pm_node_t,
};

/// BlockParameterNode — a block parameter (`def a(&b)`).
pub const pm_block_parameter_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    operator_loc: pm_location_t,
};

/// BlockNode — a `{ ... }` or `do ... end` block attached to a call.
pub const pm_block_node_t = extern struct {
    base: pm_node_t,
    locals: pm_constant_id_list_t,
    parameters: ?*pm_node_t,
    body: ?*pm_node_t,
    opening_loc: pm_location_t,
    closing_loc: pm_location_t,
};

/// DefinedNode — `defined?(expression)`.
pub const pm_defined_node_t = extern struct {
    base: pm_node_t,
    lparen_loc: pm_location_t,
    value: *pm_node_t,
    rparen_loc: pm_location_t,
    keyword_loc: pm_location_t,
};

/// LambdaNode — a `->(params) { body }` literal.
pub const pm_lambda_node_t = extern struct {
    base: pm_node_t,
    locals: pm_constant_id_list_t,
    operator_loc: pm_location_t,
    opening_loc: pm_location_t,
    closing_loc: pm_location_t,
    parameters: ?*pm_node_t,
    body: ?*pm_node_t,
};

/// BlockParametersNode — the `|...|` parameter list of a block.
pub const pm_block_parameters_node_t = extern struct {
    base: pm_node_t,
    parameters: ?*pm_parameters_node_t,
    locals: pm_node_list_t,
    opening_loc: pm_location_t,
    closing_loc: pm_location_t,
};

/// InstanceVariableWriteNode — an assignment to an instance variable.
pub const pm_instance_variable_write_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    value: *pm_node_t,
    operator_loc: pm_location_t,
};

/// GlobalVariableWriteNode — an assignment to a global variable.
pub const pm_global_variable_write_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    value: *pm_node_t,
    operator_loc: pm_location_t,
};

/// ConstantWriteNode (`MAX = 10`) and ClassVariableWriteNode (`@@n = 0`)
/// share GlobalVariableWriteNode's layout.
pub const pm_constant_write_node_t = pm_global_variable_write_node_t;
pub const pm_class_variable_write_node_t = pm_global_variable_write_node_t;

/// AssocNode — a `key => value` or `key: value` pair within a HashNode.
pub const pm_assoc_node_t = extern struct {
    base: pm_node_t,
    key: *pm_node_t,
    value: ?*pm_node_t,
    operator_loc: pm_location_t,
};

/// AndNode — a short-circuit `&&` / `and` expression.
pub const pm_and_node_t = extern struct {
    base: pm_node_t,
    left: *pm_node_t,
    right: *pm_node_t,
    operator_loc: pm_location_t,
};

/// OrNode — a short-circuit `||` / `or` expression.
pub const pm_or_node_t = extern struct {
    base: pm_node_t,
    left: *pm_node_t,
    right: *pm_node_t,
    operator_loc: pm_location_t,
};

/// ClassNode — a `class Name < Superclass ... end` definition.
pub const pm_class_node_t = extern struct {
    base: pm_node_t,
    locals: pm_constant_id_list_t,
    class_keyword_loc: pm_location_t,
    constant_path: *pm_node_t,
    inheritance_operator_loc: pm_location_t,
    superclass: ?*pm_node_t,
    body: ?*pm_node_t,
    end_keyword_loc: pm_location_t,
    name: pm_constant_id_t,
};

/// SingletonClassNode — `class << expression ... end`.
pub const pm_singleton_class_node_t = extern struct {
    base: pm_node_t,
    locals: pm_constant_id_list_t,
    class_keyword_loc: pm_location_t,
    operator_loc: pm_location_t,
    expression: *pm_node_t,
    body: ?*pm_node_t,
    end_keyword_loc: pm_location_t,
};

/// ModuleNode — a `module Name ... end` definition.
pub const pm_module_node_t = extern struct {
    base: pm_node_t,
    locals: pm_constant_id_list_t,
    module_keyword_loc: pm_location_t,
    constant_path: *pm_node_t,
    body: ?*pm_node_t,
    end_keyword_loc: pm_location_t,
    name: pm_constant_id_t,
};

/// UnlessNode — an `unless`/`else`/`end` conditional (inverted `if`).
pub const pm_unless_node_t = extern struct {
    base: pm_node_t,
    keyword_loc: pm_location_t,
    predicate: *pm_node_t,
    then_keyword_loc: pm_location_t,
    statements: ?*pm_statements_node_t,
    else_clause: ?*pm_else_node_t,
    end_keyword_loc: pm_location_t,
};

/// ForNode — a `for x in collection ... end` loop.
pub const pm_for_node_t = extern struct {
    base: pm_node_t,
    index: *pm_node_t,
    collection: *pm_node_t,
    statements: ?*pm_statements_node_t,
    for_keyword_loc: pm_location_t,
    in_keyword_loc: pm_location_t,
    do_keyword_loc: pm_location_t,
    end_keyword_loc: pm_location_t,
};

/// BreakNode / NextNode — `break [value]` / `next [value]`. Several values
/// arrive as several `arguments`.
pub const pm_break_node_t = extern struct {
    base: pm_node_t,
    arguments: ?*pm_arguments_node_t,
    keyword_loc: pm_location_t,
};
pub const pm_next_node_t = pm_break_node_t;

/// MultiWriteNode — `a, (b, *c), d = value`. `rest` is a splat (whose
/// `expression` may be null for a bare `*`) or an implicit rest (`a, = v`).
pub const pm_multi_write_node_t = extern struct {
    base: pm_node_t,
    lefts: pm_node_list_t,
    rest: ?*pm_node_t,
    rights: pm_node_list_t,
    lparen_loc: pm_location_t,
    rparen_loc: pm_location_t,
    operator_loc: pm_location_t,
    value: *pm_node_t,
};

/// MultiTargetNode — a parenthesized target list nested in a multiple
/// assignment or a `for` index (`for a, b in pairs`).
pub const pm_multi_target_node_t = extern struct {
    base: pm_node_t,
    lefts: pm_node_list_t,
    rest: ?*pm_node_t,
    rights: pm_node_list_t,
    lparen_loc: pm_location_t,
    rparen_loc: pm_location_t,
};

/// IndexTargetNode — `recv[args]` as an assignment target.
pub const pm_index_target_node_t = extern struct {
    base: pm_node_t,
    receiver: *pm_node_t,
    opening_loc: pm_location_t,
    arguments: ?*pm_arguments_node_t,
    closing_loc: pm_location_t,
    block: ?*pm_node_t,
};

/// CallTargetNode — `recv.name` as an assignment target.
pub const pm_call_target_node_t = extern struct {
    base: pm_node_t,
    receiver: *pm_node_t,
    call_operator_loc: pm_location_t,
    name: pm_constant_id_t,
    message_loc: pm_location_t,
};

/// LocalVariableOrWriteNode / LocalVariableAndWriteNode — `x ||= v`, `x &&= v`.
pub const pm_local_variable_or_write_node_t = extern struct {
    base: pm_node_t,
    name_loc: pm_location_t,
    operator_loc: pm_location_t,
    value: *pm_node_t,
    name: pm_constant_id_t,
    depth: u32,
};
pub const pm_local_variable_and_write_node_t = pm_local_variable_or_write_node_t;

/// The `||=` / `&&=` nodes for instance and global variables.
pub const pm_variable_or_write_node_t = extern struct {
    base: pm_node_t,
    name: pm_constant_id_t,
    name_loc: pm_location_t,
    operator_loc: pm_location_t,
    value: *pm_node_t,
};

/// IndexOperatorWriteNode — `recv[args] op= value`. The `||=`/`&&=` forms
/// (`pm_index_or_write_node_t`) have `operator_loc` in place of the two
/// `binary_operator` fields.
pub const pm_index_operator_write_node_t = extern struct {
    base: pm_node_t,
    receiver: ?*pm_node_t,
    call_operator_loc: pm_location_t,
    opening_loc: pm_location_t,
    arguments: ?*pm_arguments_node_t,
    closing_loc: pm_location_t,
    block: ?*pm_node_t,
    binary_operator: pm_constant_id_t,
    binary_operator_loc: pm_location_t,
    value: *pm_node_t,
};
pub const pm_index_or_write_node_t = extern struct {
    base: pm_node_t,
    receiver: ?*pm_node_t,
    call_operator_loc: pm_location_t,
    opening_loc: pm_location_t,
    arguments: ?*pm_arguments_node_t,
    closing_loc: pm_location_t,
    block: ?*pm_node_t,
    operator_loc: pm_location_t,
    value: *pm_node_t,
};

/// CallOperatorWriteNode — `recv.name op= value`; the `||=`/`&&=` forms
/// (`pm_call_or_write_node_t`) have `operator_loc` in place of the two
/// `binary_operator` fields.
pub const pm_call_operator_write_node_t = extern struct {
    base: pm_node_t,
    receiver: ?*pm_node_t,
    call_operator_loc: pm_location_t,
    message_loc: pm_location_t,
    read_name: pm_constant_id_t,
    write_name: pm_constant_id_t,
    binary_operator: pm_constant_id_t,
    binary_operator_loc: pm_location_t,
    value: *pm_node_t,
};
pub const pm_call_or_write_node_t = extern struct {
    base: pm_node_t,
    receiver: ?*pm_node_t,
    call_operator_loc: pm_location_t,
    message_loc: pm_location_t,
    read_name: pm_constant_id_t,
    write_name: pm_constant_id_t,
    operator_loc: pm_location_t,
    value: *pm_node_t,
};

/// CaseNode — a `case ... when ... end` expression.
pub const pm_case_node_t = extern struct {
    base: pm_node_t,
    predicate: ?*pm_node_t,
    conditions: pm_node_list_t,
    else_clause: ?*pm_else_node_t,
    case_keyword_loc: pm_location_t,
    end_keyword_loc: pm_location_t,
};

pub const pm_case_match_node_t = extern struct {
    base: pm_node_t,
    predicate: ?*pm_node_t,
    conditions: pm_node_list_t,
    else_clause: ?*pm_else_node_t,
    case_keyword_loc: pm_location_t,
    end_keyword_loc: pm_location_t,
};

pub const pm_in_node_t = extern struct {
    base: pm_node_t,
    pattern: *pm_node_t,
    statements: ?*pm_statements_node_t,
    in_loc: pm_location_t,
    then_loc: pm_location_t,
};

pub const pm_array_pattern_node_t = extern struct {
    base: pm_node_t,
    constant: ?*pm_node_t,
    requireds: pm_node_list_t,
    rest: ?*pm_node_t,
    posts: pm_node_list_t,
    opening_loc: pm_location_t,
    closing_loc: pm_location_t,
};

pub const pm_splat_node_t = extern struct {
    base: pm_node_t,
    operator_loc: pm_location_t,
    expression: ?*pm_node_t,
};

pub const pm_find_pattern_node_t = extern struct {
    base: pm_node_t,
    constant: ?*pm_node_t,
    left: *pm_splat_node_t,
    requireds: pm_node_list_t,
    right: *pm_splat_node_t,
    opening_loc: pm_location_t,
    closing_loc: pm_location_t,
};

pub const pm_hash_pattern_node_t = extern struct {
    base: pm_node_t,
    constant: ?*pm_node_t,
    elements: pm_node_list_t,
    rest: ?*pm_node_t,
    opening_loc: pm_location_t,
    closing_loc: pm_location_t,
};

/// AssocSplatNode — `**rest` in a hash pattern (`value` is null for `**`).
pub const pm_assoc_splat_node_t = extern struct {
    base: pm_node_t,
    value: ?*pm_node_t,
    operator_loc: pm_location_t,
};

/// CapturePatternNode — `pattern => name` inside a pattern.
pub const pm_capture_pattern_node_t = extern struct {
    base: pm_node_t,
    value: *pm_node_t,
    target: *pm_node_t,
    operator_loc: pm_location_t,
};

/// MatchPredicateNode (`value in pattern`) and MatchRequiredNode
/// (`value => pattern`) share this layout.
pub const pm_match_node_t = extern struct {
    base: pm_node_t,
    value: *pm_node_t,
    pattern: *pm_node_t,
    operator_loc: pm_location_t,
};

/// PinnedVariableNode — `^x`, `^@x`, `^$x` in a pattern.
pub const pm_pinned_variable_node_t = extern struct {
    base: pm_node_t,
    variable: *pm_node_t,
    operator_loc: pm_location_t,
};

/// PinnedExpressionNode — `^(expression)` in a pattern.
pub const pm_pinned_expression_node_t = extern struct {
    base: pm_node_t,
    expression: *pm_node_t,
    operator_loc: pm_location_t,
    lparen_loc: pm_location_t,
    rparen_loc: pm_location_t,
};

pub const pm_implicit_node_t = extern struct {
    base: pm_node_t,
    value: *pm_node_t,
};

pub const pm_alternation_pattern_node_t = extern struct {
    base: pm_node_t,
    left: *pm_node_t,
    right: *pm_node_t,
    operator_loc: pm_location_t,
};

/// WhenNode — a single `when` clause within a CaseNode.
pub const pm_when_node_t = extern struct {
    base: pm_node_t,
    keyword_loc: pm_location_t,
    conditions: pm_node_list_t,
    then_keyword_loc: pm_location_t,
    statements: ?*pm_statements_node_t,
};

/// BeginNode — a `begin ... rescue ... else ... ensure ... end` block.
pub const pm_begin_node_t = extern struct {
    base: pm_node_t,
    begin_keyword_loc: pm_location_t,
    statements: ?*pm_statements_node_t,
    rescue_clause: ?*pm_rescue_node_t,
    else_clause: ?*pm_else_node_t,
    ensure_clause: ?*pm_ensure_node_t,
    end_keyword_loc: pm_location_t,
};

/// RescueNode — a single `rescue` clause within a BeginNode.
pub const pm_rescue_node_t = extern struct {
    base: pm_node_t,
    keyword_loc: pm_location_t,
    exceptions: pm_node_list_t,
    operator_loc: pm_location_t,
    reference: ?*pm_node_t,
    then_keyword_loc: pm_location_t,
    statements: ?*pm_statements_node_t,
    subsequent: ?*pm_rescue_node_t,
};

/// EnsureNode — the `ensure` clause of a BeginNode.
pub const pm_ensure_node_t = extern struct {
    base: pm_node_t,
    ensure_keyword_loc: pm_location_t,
    statements: ?*pm_statements_node_t,
    end_keyword_loc: pm_location_t,
};

/// ReturnNode — a `return` statement.
pub const pm_return_node_t = extern struct {
    base: pm_node_t,
    keyword_loc: pm_location_t,
    arguments: ?*pm_arguments_node_t,
};

/// YieldNode — a `yield` to the attached block.
pub const pm_yield_node_t = extern struct {
    base: pm_node_t,
    keyword_loc: pm_location_t,
    lparen_loc: pm_location_t,
    arguments: ?*pm_arguments_node_t,
    rparen_loc: pm_location_t,
};

/// Return the value of an IntegerNode as a `u32`, or null if the node is not
/// an integer or its value does not fit into a `u32`.
pub fn integerValue(node: *const pm_node_t) ?u32 {
    if (node.type != PM_INTEGER_NODE) return null;
    const integer: *const pm_integer_node_t = @ptrCast(@alignCast(node));
    if (integer.value.length != 0) return null; // Big integer.
    return integer.value.value;
}

/// Return the source slice covered by a location.
pub fn slice(source: []const u8, location: pm_location_t) []const u8 {
    return source[location.start .. location.start + location.length];
}

/// Return the bytes backing a Prism `pm_string_t` (e.g. a node's
/// `unescaped` field) as a Zig slice.
pub fn stringValue(s: pm_string_t) []const u8 {
    if (s.source == null or s.length == 0) return &.{};
    return s.source.?[0..s.length];
}

/// The levels of errors generated during parsing.
pub const pm_error_level_t = enum(c_int) {
    /// For errors that should raise a syntax error.
    syntax = 0,
    /// For errors that should raise an argument error.
    argument = 1,
    /// For errors that should raise a load error.
    load = 2,
};

/// The levels of warnings generated during parsing.
pub const pm_warning_level_t = enum(c_int) {
    /// For warnings which should be emitted if $VERBOSE != nil.
    default = 0,
    /// For warnings which should be emitted if $VERBOSE == true.
    verbose = 1,
};

/// Callback invoked by `pm_parser_errors_each` / `pm_parser_warnings_each`.
pub const pm_diagnostic_callback_t = *const fn (
    diagnostic: *const pm_diagnostic_t,
    data: ?*anyopaque,
) callconv(.c) void;

//------------------------------------------------------------------------------
// Version
//------------------------------------------------------------------------------

/// Returns the Prism version string (e.g. `"1.9.0"`).
pub extern fn pm_version() [*:0]const u8;

/// Return the Prism version as a Zig slice (null-terminated).
pub fn version() [:0]const u8 {
    return std.mem.sliceTo(pm_version(), 0);
}

//------------------------------------------------------------------------------
// Arena
//------------------------------------------------------------------------------

/// Allocate a new arena. Aborts on OOM.
pub extern fn pm_arena_new() *pm_arena_t;

/// Free the arena and all memory it holds.
pub extern fn pm_arena_free(arena: *pm_arena_t) void;

//------------------------------------------------------------------------------
// Options
//------------------------------------------------------------------------------

/// Allocate a new options struct with default values.
/// Must be freed with `pm_options_free()`.
pub extern fn pm_options_new() *pm_options_t;

/// Free an options struct.
pub extern fn pm_options_free(options: *pm_options_t) void;

/// Allocate `scopes_count` scopes of already-defined local variables on
/// `options` (the outermost first).
pub extern fn pm_options_scopes_init(options: *pm_options_t, scopes_count: usize) bool;
pub extern fn pm_options_scope_mut(options: *pm_options_t, index: usize) *pm_options_scope_t;
pub extern fn pm_options_scope_init(scope: *pm_options_scope_t, locals_count: usize) void;
pub extern fn pm_options_scope_local_mut(scope: *pm_options_scope_t, index: usize) *pm_string_t;
/// Point `string` at `length` bytes of `source`, which it doesn't own.
pub extern fn pm_string_constant_init(string: *pm_string_t, source: [*]const u8, length: usize) void;

//------------------------------------------------------------------------------
// Parser
//------------------------------------------------------------------------------

/// Initialize a parser in caller-provided storage.
///
/// LOW-LEVEL: this is Prism's internal entry point (prism/internal/parser.h).
/// `parser` must point to storage of at least `sizeof(pm_parser_t)` bytes,
/// a size only available from Prism's internal headers. Prefer
/// `pm_parser_new()`, which allocates and initializes in one call.
/// Pair with `pm_parser_cleanup()` (not `pm_parser_free()`).
pub extern fn pm_parser_init(
    arena: *pm_arena_t,
    parser: *pm_parser_t,
    source: [*]const u8,
    size: usize,
    options: ?*const pm_options_t,
) void;

/// Free the internal memory of a parser initialized with `pm_parser_init()`,
/// without freeing the parser storage itself.
pub extern fn pm_parser_cleanup(parser: *pm_parser_t) void;

/// Allocate and initialize a new parser.
/// `source` must live for the duration of the parse; `options` may be null.
pub extern fn pm_parser_new(
    arena: *pm_arena_t,
    source: [*]const u8,
    size: usize,
    options: ?*const pm_options_t,
) *pm_parser_t;

/// Free the parser and its internal memory (including diagnostics).
/// Does not free the arena or the AST.
pub extern fn pm_parser_free(parser: *pm_parser_t) void;

/// Whether appending input could complete an otherwise invalid parse.
pub extern fn pm_parser_continuable(parser: *const pm_parser_t) bool;

/// Parse the source and return the root node. This is the function the C API
/// historically called `pm_parser_parse()`; upstream it is simply `pm_parse()`.
/// Prism always returns a `pm_program_node_t` root, even on syntax errors —
/// use `success()` / `errors()` to check for parse failures.
pub extern fn pm_parse(parser: *pm_parser_t) *pm_node_t;

//------------------------------------------------------------------------------
// Node introspection
//------------------------------------------------------------------------------

/// Return a human-readable name for a node type (the enum constant name,
/// e.g. `"PM_INTEGER_NODE"`). Meant for debugging; not stable across
/// Prism versions.
pub extern fn pm_node_type(node_type: pm_node_type_t) [*:0]const u8;

/// Return the human-readable type name of a node (e.g. `"PM_PROGRAM_NODE"`).
pub fn nodeTypeName(node: *const pm_node_t) [:0]const u8 {
    return std.mem.sliceTo(pm_node_type(node.type), 0);
}

/// Return the unique identifier of a node. This is the Zig equivalent of the
/// historical `pm_node_id()` accessor: in the current C API the identifier is
/// the public `node_id` field of `pm_node_t`, deterministic based on the
/// source and unique across parses of the same source.
pub fn nodeId(node: *const pm_node_t) u32 {
    return node.node_id;
}

/// Destroy an individual AST node.
///
/// In arena-based Prism every node is owned by the `pm_arena_t` passed to the
/// parser and cannot be freed individually, so this is a documented no-op
/// kept for parity with the historical `pm_node_destroy()` C API. All AST
/// memory is released at once by `pm_arena_free()`.
pub fn nodeDestroy(node: *pm_node_t) void {
    _ = node;
}

//------------------------------------------------------------------------------
// Diagnostics (raw C API)
//------------------------------------------------------------------------------

/// Returns the number of errors recorded by the parser.
pub extern fn pm_parser_errors_size(parser: *const pm_parser_t) usize;

/// Returns the number of warnings recorded by the parser.
pub extern fn pm_parser_warnings_size(parser: *const pm_parser_t) usize;

/// Invoke `callback` once for each error recorded by the parser.
pub extern fn pm_parser_errors_each(
    parser: *const pm_parser_t,
    callback: pm_diagnostic_callback_t,
    data: ?*anyopaque,
) void;

/// Invoke `callback` once for each warning recorded by the parser.
pub extern fn pm_parser_warnings_each(
    parser: *const pm_parser_t,
    callback: pm_diagnostic_callback_t,
    data: ?*anyopaque,
) void;

/// Return the human-readable name of the diagnostic's ID (e.g.
/// `"def_endless_setter"`). This supersedes the historical
/// `pm_diagnostic_id_human()` C API, which upstream renamed and made
/// internal. Meant for debugging and error reporting, not programmatic
/// checks. Static storage; do not free.
pub extern fn pm_diagnostic_type(diagnostic: *const pm_diagnostic_t) [*:0]const u8;

/// Return the human-readable message of the diagnostic.
pub extern fn pm_diagnostic_message(diagnostic: *const pm_diagnostic_t) [*:0]const u8;

/// Return the source location of the diagnostic.
pub extern fn pm_diagnostic_location(diagnostic: *const pm_diagnostic_t) pm_location_t;

/// Return the error level of the diagnostic. Only meaningful for diagnostics
/// obtained via `errors()` / `pm_parser_errors_each()`.
pub extern fn pm_diagnostic_error_level(diagnostic: *const pm_diagnostic_t) pm_error_level_t;

/// Return the warning level of the diagnostic. Only meaningful for
/// diagnostics obtained via `warnings()` / `pm_parser_warnings_each()`.
pub extern fn pm_diagnostic_warning_level(diagnostic: *const pm_diagnostic_t) pm_warning_level_t;

//------------------------------------------------------------------------------
// Error-handling wrappers
//------------------------------------------------------------------------------

/// A snapshot of a parser diagnostic, safe to use after the parser is freed.
///
/// `message` is owned by the allocator passed to `errors()` / `warnings()` /
/// `parseChecked()`; free the whole list with `freeDiagnostics()`.
pub const Diagnostic = struct {
    /// Human-readable diagnostic ID (e.g. `"def_endless_setter"`).
    /// Static C storage; always valid, do not free.
    id: [:0]const u8,
    /// Formatted human-readable message. Owned by the caller.
    message: [:0]u8,
    /// Byte range of the offending source.
    location: pm_location_t,
    /// Severity level (error or warning level, depending on origin).
    level: Level,

    pub const Level = union(enum) {
        err: pm_error_level_t,
        warn: pm_warning_level_t,
    };
};

/// Return the number of errors recorded by the parser.
pub fn errorCount(parser: *const pm_parser_t) usize {
    return pm_parser_errors_size(parser);
}

/// Return the number of warnings recorded by the parser.
pub fn warningCount(parser: *const pm_parser_t) usize {
    return pm_parser_warnings_size(parser);
}

/// Return true if the parser recorded no errors.
pub fn success(parser: *const pm_parser_t) bool {
    return errorCount(parser) == 0;
}

/// Collect the parser's errors into an owned snapshot list.
/// Free the result with `freeDiagnostics()`.
pub fn errors(allocator: std.mem.Allocator, parser: *const pm_parser_t) std.mem.Allocator.Error![]Diagnostic {
    return collectDiagnostics(allocator, parser, .err);
}

/// Collect the parser's warnings into an owned snapshot list.
/// Free the result with `freeDiagnostics()`.
pub fn warnings(allocator: std.mem.Allocator, parser: *const pm_parser_t) std.mem.Allocator.Error![]Diagnostic {
    return collectDiagnostics(allocator, parser, .warn);
}

/// Free a diagnostic list returned by `errors()` / `warnings()` (including
/// every owned message) plus the list storage itself.
pub fn freeDiagnostics(allocator: std.mem.Allocator, diags: []Diagnostic) void {
    for (diags) |diag| allocator.free(diag.message);
    allocator.free(diags);
}

/// The result of `parseChecked()`: the AST root plus owned diagnostics.
///
/// `root` is owned by the Prism arena passed to `parseChecked()` and stays
/// valid until `pm_arena_free()`. `errors` and `warnings` are owned by the
/// caller; release them with `deinit()`.
pub const ParseReport = struct {
    root: *pm_node_t,
    errors: []Diagnostic,
    warnings: []Diagnostic,
    continuable: bool = false,

    /// True when the parse produced no errors.
    pub fn success(self: ParseReport) bool {
        return self.errors.len == 0;
    }

    /// Free the owned diagnostic lists.
    pub fn deinit(self: *ParseReport, allocator: std.mem.Allocator) void {
        freeDiagnostics(allocator, self.errors);
        freeDiagnostics(allocator, self.warnings);
        self.* = undefined;
    }
};

/// Parse a Ruby source string and report diagnostics.
///
/// The AST is owned by `arena` (free with `pm_arena_free()`); `source` must
/// outlive the parse. The returned diagnostics are snapshots owned by
/// `allocator` and remain valid after the parser is freed — call
/// `report.deinit(allocator)` when done.
pub fn parseChecked(
    arena: *pm_arena_t,
    source: []const u8,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!ParseReport {
    return parseCheckedWithLocals(arena, source, allocator, &.{});
}

/// `parseChecked` with `locals` already defined variables in scope, so a
/// bare `name` that is one of them parses as a variable read rather than a
/// method call (a REPL input, `eval`). The names must outlive the arena.
pub fn parseCheckedWithLocals(
    arena: *pm_arena_t,
    source: []const u8,
    allocator: std.mem.Allocator,
    locals: []const []const u8,
) std.mem.Allocator.Error!ParseReport {
    var options: ?*pm_options_t = null;
    defer if (options) |o| pm_options_free(o);
    if (locals.len > 0) {
        const o = pm_options_new();
        options = o;
        if (!pm_options_scopes_init(o, 1)) return error.OutOfMemory;
        const scope = pm_options_scope_mut(o, 0);
        pm_options_scope_init(scope, locals.len);
        for (locals, 0..) |name, i| pm_string_constant_init(pm_options_scope_local_mut(scope, i), name.ptr, name.len);
    }
    const parser = pm_parser_new(arena, source.ptr, source.len, options);
    defer pm_parser_free(parser);

    const root = pm_parse(parser);

    // Diagnostics live in the parser's internal metadata arena, so snapshot
    // them before `pm_parser_free()` runs.
    const errs = try errors(allocator, parser);
    errdefer freeDiagnostics(allocator, errs);

    const warns = try warnings(allocator, parser);

    return .{ .root = root, .errors = errs, .warnings = warns, .continuable = pm_parser_continuable(parser) };
}

const DiagnosticKind = enum { err, warn };

const CollectContext = struct {
    allocator: std.mem.Allocator,
    kind: DiagnosticKind,
    list: std.ArrayList(Diagnostic),
    failed: bool,
};

fn collectDiagnostics(
    allocator: std.mem.Allocator,
    parser: *const pm_parser_t,
    kind: DiagnosticKind,
) std.mem.Allocator.Error![]Diagnostic {
    var ctx: CollectContext = .{
        .allocator = allocator,
        .kind = kind,
        .list = .empty,
        .failed = false,
    };

    switch (kind) {
        .err => pm_parser_errors_each(parser, collectOne, &ctx),
        .warn => pm_parser_warnings_each(parser, collectOne, &ctx),
    }

    if (ctx.failed) {
        for (ctx.list.items) |diag| allocator.free(diag.message);
        ctx.list.deinit(allocator);
        return error.OutOfMemory;
    }

    return ctx.list.toOwnedSlice(allocator);
}

fn collectOne(diagnostic: *const pm_diagnostic_t, data: ?*anyopaque) callconv(.c) void {
    const ctx: *CollectContext = @ptrCast(@alignCast(data orelse return));
    if (ctx.failed) return;

    const message = std.mem.sliceTo(pm_diagnostic_message(diagnostic), 0);
    const owned_message = ctx.allocator.dupeZ(u8, message) catch {
        ctx.failed = true;
        return;
    };

    const level: Diagnostic.Level = switch (ctx.kind) {
        .err => .{ .err = pm_diagnostic_error_level(diagnostic) },
        .warn => .{ .warn = pm_diagnostic_warning_level(diagnostic) },
    };

    ctx.list.append(ctx.allocator, .{
        .id = std.mem.sliceTo(pm_diagnostic_type(diagnostic), 0),
        .message = owned_message,
        .location = pm_diagnostic_location(diagnostic),
        .level = level,
    }) catch {
        ctx.allocator.free(owned_message);
        ctx.failed = true;
    };
}

//------------------------------------------------------------------------------
// Convenience helpers
//------------------------------------------------------------------------------

/// Parse a Ruby source string and return the root AST node.
/// The caller owns the arena and must call `pm_arena_free()` when done.
///
/// Note: this discards diagnostics. Prefer `parseChecked()` when parse
/// errors must be detected and reported.
pub fn parse(arena: *pm_arena_t, source: []const u8) *pm_node_t {
    const parser = pm_parser_new(arena, source.ptr, source.len, null);
    defer pm_parser_free(parser);
    return pm_parse(parser);
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

test "prism version is non-empty" {
    const v = version();
    try std.testing.expect(v.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, v, ".") != null);
}

test "parse simple integer literal" {
    const arena = pm_arena_new();
    defer pm_arena_free(arena);

    const root = parse(arena, "42");
    const node_type_name = std.mem.sliceTo(pm_node_type(root.type), 0);

    // Prism v1.9.0: a single integer literal parses as a StatementsNode
    // wrapping an IntegerNode. We just verify parsing succeeds and the root
    // node has a known type.
    try std.testing.expect(root.type > 0);
    try std.testing.expect(node_type_name.len > 0);
}

test "parseChecked succeeds on valid source" {
    const arena = pm_arena_new();
    defer pm_arena_free(arena);

    // `puts 1` produces neither errors nor warnings.
    var report = try parseChecked(arena, "puts 1", std.testing.allocator);
    defer report.deinit(std.testing.allocator);

    try std.testing.expect(report.success());
    try std.testing.expectEqual(@as(usize, 0), report.errors.len);
    try std.testing.expectEqual(@as(usize, 0), report.warnings.len);
    try std.testing.expectEqual(PM_PROGRAM_NODE, report.root.type);
    try std.testing.expectEqualStrings("PM_PROGRAM_NODE", nodeTypeName(report.root));
}

test "parseChecked collects syntax errors" {
    const arena = pm_arena_new();
    defer pm_arena_free(arena);

    const source = "def foo";
    var report = try parseChecked(arena, source, std.testing.allocator);
    defer report.deinit(std.testing.allocator);

    // Prism still produces a (partial) AST, but records errors.
    try std.testing.expect(!report.success());
    try std.testing.expect(report.errors.len > 0);

    const diag = report.errors[0];
    try std.testing.expect(diag.id.len > 0);
    try std.testing.expect(diag.message.len > 0);
    // EOF diagnostics point one past the last byte (start == source.len).
    try std.testing.expect(diag.location.start <= source.len);
    try std.testing.expect(diag.level == .err);
}

test "node ids are unique per node" {
    const arena = pm_arena_new();
    defer pm_arena_free(arena);

    const root = parse(arena, "1; 2");
    try std.testing.expectEqual(PM_PROGRAM_NODE, root.type);

    const program: *pm_program_node_t = @ptrCast(@alignCast(root));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    try std.testing.expect(statements.body.size >= 2);

    const first = statements.body.nodes.?[0];
    const second = statements.body.nodes.?[1];
    try std.testing.expect(nodeId(first) != nodeId(second));
}

test "nodeDestroy is a safe no-op under arena allocation" {
    const arena = pm_arena_new();
    defer pm_arena_free(arena);

    const root = parse(arena, "42");
    nodeDestroy(root);

    // The node remains fully usable: memory is owned by the arena.
    try std.testing.expectEqual(PM_PROGRAM_NODE, root.type);
    try std.testing.expectEqualStrings("PM_PROGRAM_NODE", nodeTypeName(root));
}

test "errors and warnings wrappers on a live parser" {
    const arena = pm_arena_new();
    defer pm_arena_free(arena);

    const source = "1 +";
    const parser = pm_parser_new(arena, source.ptr, source.len, null);
    defer pm_parser_free(parser);

    _ = pm_parse(parser);

    try std.testing.expect(!success(parser));
    try std.testing.expect(errorCount(parser) > 0);

    const errs = try errors(std.testing.allocator, parser);
    defer freeDiagnostics(std.testing.allocator, errs);
    try std.testing.expect(errs.len == errorCount(parser));
    try std.testing.expect(errs[0].message.len > 0);

    const warns = try warnings(std.testing.allocator, parser);
    defer freeDiagnostics(std.testing.allocator, warns);
    try std.testing.expect(warns.len == warningCount(parser));
}

test "options lifecycle" {
    const options = pm_options_new();
    pm_options_free(options);
}

test "end-to-end: parse and walk '1 + 2'" {
    const arena = pm_arena_new();
    defer pm_arena_free(arena);

    const source = "1 + 2";
    var report = try parseChecked(arena, source, std.testing.allocator);
    defer report.deinit(std.testing.allocator);

    // The parse succeeds with no syntax errors.
    try std.testing.expect(report.success());

    // The root is a ProgramNode.
    const root = report.root;
    try std.testing.expectEqual(PM_PROGRAM_NODE, root.type);

    // ProgramNode -> StatementsNode with a single statement.
    const program: *pm_program_node_t = @ptrCast(@alignCast(root));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(PM_STATEMENTS_NODE, statements.base.type);
    try std.testing.expectEqual(@as(usize, 1), statements.body.size);

    // The statement is the `+` operation. Vendored Prism (v1.x) represents
    // binary operators as a CallNode (the historical PM_BINARY_NODE was
    // removed upstream): receiver `1`, message `+`, arguments `[2]`.
    const stmt = statements.body.nodes.?[0];
    try std.testing.expectEqual(PM_CALL_NODE, stmt.type);

    const call: *pm_call_node_t = @ptrCast(@alignCast(stmt));
    try std.testing.expectEqualStrings("+", slice(source, call.message_loc));

    // Left child: IntegerNode with value 1.
    const receiver = call.receiver orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(PM_INTEGER_NODE, receiver.type);
    try std.testing.expectEqual(@as(?u32, 1), integerValue(receiver));

    // Right child: a single IntegerNode argument with value 2.
    const arguments = call.arguments orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), arguments.arguments.size);
    const argument = arguments.arguments.nodes.?[0];
    try std.testing.expectEqual(PM_INTEGER_NODE, argument.type);
    try std.testing.expectEqual(@as(?u32, 2), integerValue(argument));

    // Cleanup is handled by the defers above: report.deinit() frees the
    // diagnostic snapshots and pm_arena_free() frees the entire AST. The
    // testing allocator reports any leak as a test failure.
}
