//! Bytecode instruction set for the Fola VM.
//!
//! Encoding: every instruction begins with a single opcode byte (`OpCode`,
//! backed by `u8`), optionally followed by fixed-width operand bytes —
//! variable only in the sense that different opcodes carry different
//! numbers/widths of operands, not that any single opcode's operand length
//! varies at runtime. `operands()` describes that per-opcode layout so a
//! future compiler/disassembler can encode/decode without a second,
//! hand-maintained switch.
//!
//! Jump and handler targets are absolute `u32` bytecode offsets, so a
//! program (every def body and required file compiles into one chunk) can
//! exceed 64 KB. Constant-pool indices (constants, method/ivar/global/class
//! names, function slots) are `u32` too (`OperandKind.pool`), since every def
//! body and required file shares one pool. Local and upvalue slots, and
//! collection counts, are `u16` (per function, so 65,536 is not a practical
//! limit); a `u8` index would cap locals at 256, too small even for a modest
//! script. Call arity (`argc`) and the `has_block` flag stay `u8` since
//! call arity realistically never exceeds 255.
//!
//! This module defines the instruction set only — no compiler (AST ->
//! bytecode) or VM execution loop lives here yet; see `fola_plan.md` Weeks
//! 9-11 for the planned pipeline.

const std = @import("std");

/// A single bytecode instruction. One byte on the wire (`@intFromEnum`).
pub const OpCode = enum(u8) {
    // -- Stack --

    /// Push `constants[idx]` (operand: u32 constant-pool index).
    push_const,
    /// Push the value of local slot `idx` (operand: u16 local index).
    push_local,
    /// Push the value of global `idx` (operand: u32 global-name pool index).
    push_global,
    /// Push the current method receiver (`self`). No operand.
    push_self,
    /// Push `nil`. No operand.
    push_nil,
    /// Push `true`. No operand.
    push_true,
    /// Push `false`. No operand.
    push_false,
    /// Pop and discard the top of stack. No operand.
    pop,
    /// Duplicate the top of stack (push a second copy). No operand.
    dup,
    /// Swap the top two stack values in place. No operand.
    swap,

    // -- Arithmetic --

    /// Pop b, a; push `a + b`. No operand.
    add,
    /// Pop b, a; push `a - b`. No operand.
    sub,
    /// Pop b, a; push `a * b`. No operand.
    mul,
    /// Pop b, a; push `a / b`. No operand. VM raises on division by zero.
    div,
    /// Pop b, a; push `a % b`. No operand. VM raises on division by zero.
    mod,
    /// Pop b, a; push `a ** b`. No operand.
    pow,
    /// Pop a; push `-a`. No operand.
    negate,

    // -- Comparison --

    /// Pop b, a; push `a == b`. No operand.
    eq,
    /// Pop b, a; push `a != b`. No operand.
    neq,
    /// Pop b, a; push `a < b`. No operand.
    lt,
    /// Pop b, a; push `a > b`. No operand.
    gt,
    /// Pop b, a; push `a <= b`. No operand.
    leq,
    /// Pop b, a; push `a >= b`. No operand.
    geq,

    // -- Logical --

    /// Pop b, a; push `a && b` (Ruby truthiness). No operand.
    and_op,
    /// Pop b, a; push `a || b` (Ruby truthiness). No operand.
    or_op,
    /// Pop a; push `!a` (Ruby truthiness). No operand.
    not_op,

    // -- Bitwise --

    /// Pop b, a; push `a & b`. Integers only. No operand.
    bit_and,
    /// Pop b, a; push `a | b`. Integers only. No operand.
    bit_or,
    /// Pop b, a; push `a ^ b`. Integers only. No operand.
    bit_xor,
    /// Pop b, a; push `a << b`. Integers only. No operand.
    lshift,
    /// Pop b, a; push `a >> b`. Integers only. No operand.
    rshift,

    // -- Control Flow --

    /// Unconditional jump (operand: u32 absolute bytecode offset).
    jump,
    /// Pop condition; jump if falsy (operand: u32 absolute bytecode offset).
    jump_if_false,
    /// Pop condition; jump if truthy (operand: u32 absolute bytecode offset).
    jump_if_true,
    /// Pop the return value and return from the current call frame. No operand.
    return_op,

    // -- Variables --

    /// Pop value; store into local slot `idx` (operand: u16 local index).
    set_local,
    /// Pop value; store into global `idx` (operand: u32 global-name pool index).
    set_global,
    /// Push instance variable `idx` of `self` (operand: u32 ivar-name pool index).
    get_ivar,
    /// Pop value; store into instance variable `idx` of `self` (operand: u32 ivar-name pool index).
    set_ivar,

    // -- Calls --

    /// Call a value on the stack directly (operands: u8 argc, u8 has_block).
    /// Pops `argc` args plus the callee, pushes the result.
    call,
    /// Dispatch a method call by name (operands: u32 name-pool index, u8 argc).
    /// Pops `argc` args plus the receiver, pushes the result. The argc
    /// byte's top bit is the `IMPLICIT_SELF` flag.
    call_method,
    /// Yield to the current block (operand: u8 argc). Pops `argc` args, pushes the block's result.
    yield_op,
    /// Pop the return value and return from the current block frame. No operand.
    return_block,

    // -- Exceptions --
    //
    // Not part of fola_plan.md's Week 9 spec (hence past the original 43
    // opcodes) — added for Week 11's exception-handling slice. A `begin`
    // block's protected region is preceded by one `push_handler` per
    // `rescue` clause (in reverse source order, so the first-written clause
    // ends up nearest the top of the handler stack and is tried first) and
    // closed by one matching `pop_handler` per clause on the region's
    // normal-completion path. `ensure` is not a separate opcode: it's
    // compiled as a `push_handler` with a sentinel "catch everything" class
    // (see `VM.CATCH_ALL_CLASS`) whose handler body runs the `ensure` code
    // then re-`raise`s the same exception, plus a duplicate of that same
    // body inlined on the normal-completion path.

    /// Pop the top of stack as an exception value and unwind to the
    /// nearest handler (pushed by `push_handler`) whose class matches —
    /// walking the exception's class/superclass chain — discarding
    /// non-matching handlers along the way. Restores the operand stack and
    /// call-frame stack to their depths when that handler's `push_handler`
    /// ran, then pushes the exception value back and jumps to the
    /// handler's body. No operand. If no handler matches, the VM reports
    /// `error.UncaughtException`.
    raise,
    /// Register an exception handler for the protected region starting
    /// right after this instruction (operands: u32 class-pool index —
    /// `VM.CATCH_ALL_CLASS` matches any exception — and u32 absolute
    /// bytecode offset of the handler body).
    push_handler,
    /// Discard the nearest-pushed handler still on the handler stack (used
    /// on a protected region's normal-completion path, once its `rescue`
    /// clauses no longer apply). No operand.
    pop_handler,
    /// Re-enter the nearest handler's protected region from the top:
    /// restores the operand/frame stacks to that handler's entry depth,
    /// re-registers it, and jumps to its `push_handler`-time bytecode
    /// offset. No operand. Reports `error.InvalidRetry` outside a handler
    /// body.
    retry_op,

    // -- Classes & Modules --
    //
    // Added for issue #209 (compiling `class`/`module` from source). A
    // class body is compiled like a zero-argument function guarded by a
    // `jump` (the same layout as a `def` body); `define_class` /
    // `define_module` push the class, `exec_class_body` then runs that body
    // with the class as `self`, and every `def` inside it lowers to
    // `define_method`, which installs the method on the current `self`.

    /// Create or reopen the class named by `name_idx` (operands: u32
    /// name-pool index, a `.symbol` constant; u8 `has_superclass`). When
    /// `has_superclass` is set, pops the superclass (a `.class`) first.
    /// Reopening an existing class with a different superclass reports
    /// `error.SuperclassMismatch`. Pushes the class.
    define_class,
    /// Create or reopen the module named by `name_idx` (operand: u32
    /// name-pool index). Pushes the module.
    define_module,
    /// Pop a class/module and run the zero-argument bytecode function at
    /// constant `func_idx` with it as `self` (operand: u32 constant-pool
    /// index). Pushes the body's result once it returns.
    exec_class_body,
    /// Install the function at constant `func_idx` as a method named after
    /// the function on the current `self` (operands: u32 constant-pool
    /// index, u8 `singleton`). `self` must be a class/module, or `nil` (the
    /// top-level frame), where the method becomes a top-level method that
    /// any receiver can reach as a last resort. `singleton` installs it as
    /// a class method (`def self.foo`) instead. No stack effect.
    define_method,
    /// `def obj.name`: pops the receiver and installs the compiled method
    /// (operand: pool func_idx) as its singleton method. A class or module
    /// gets a class method; an object gets a per-object singleton class.
    define_singleton_on,
    /// Push the named constant (operand: u32 name-pool index), looked up
    /// as described under "-- Constants & Class Variables --" below.
    /// Reports `error.UndefinedConstant` if there's none.
    push_constant,

    // -- Blocks & Exceptions from source --
    //
    // Added for issue #211 (compiling blocks, `yield`, `raise` and
    // `begin`/`rescue`/`ensure`/`retry`). A block literal is a `.closure`
    // constant pushed with `push_const` just before a `call` (with
    // `has_block`) or `call_method_block`. The callee's frame remembers
    // which frame the block came from, so the block body runs with that
    // frame's `self` and `yield` target, and reaches its locals through
    // `push_upvalue`/`set_upvalue`.
    //
    // The compiler lowers `begin`/`rescue` to a single catch-all
    // `push_handler` whose handler body tests each `rescue` clause's
    // classes in source order with `match_exception`, and re-`raise`s if
    // none match. (Per-clause `push_handler`s can't be used, since a
    // clause's class is only known at run time.) `ensure` uses the
    // catch-all layout described above, and `retry` jumps back to the
    // `rescue` handler's `push_handler`.

    /// Like `call_method` (same operands), but a block (`.closure`) sits on
    /// top of the stack, above the arguments, and is passed to the method.
    call_method_block,
    /// Push local `slot` of the scope `depth` block levels out from the
    /// current block (operands: u8 depth >= 1, u16 slot).
    push_upvalue,
    /// Pop value; store it into local `slot` of the scope `depth` block
    /// levels out (operands: u8 depth >= 1, u16 slot).
    set_upvalue,
    /// Push whether the current method was called with a block
    /// (`block_given?`). No operand.
    block_given,
    /// Pop a class; push whether the exception beneath it (left in place)
    /// is an instance of it or of a subclass. Reports `error.TypeMismatch`
    /// if the popped value isn't a class or module. No operand.
    match_exception,
    /// Pop `argc` (0-2) arguments of a `raise` call and push the exception
    /// object they describe, following `Kernel#raise` (operand: u8 argc):
    /// a string message makes a `RuntimeError`, a class makes an instance
    /// of it, an exception object is used as is, and a class plus message
    /// makes an instance with that message. With no arguments, pushes the
    /// exception currently being rescued, or a `RuntimeError` if none.
    build_exception,

    // -- Method parameters --
    //
    // Added for issue #212 (full `def` parameter support). A call to a
    // method whose parameters aren't all plain required positionals binds
    // its arguments in the VM (see `args.zig`): optionals, `*rest`, posts,
    // keywords, `**kwrest` and `&block` each get a local slot, in
    // declaration order. A parameter with a default that the call didn't
    // supply is left `nil` and flagged in the frame; the method body opens
    // with one `jump_if_arg_given` per such parameter, skipping the code
    // that evaluates and stores its default when the caller passed it.
    // Keyword arguments reach the callee as a trailing Hash built by
    // `build_hash`.

    /// Jump if the current call supplied parameter `param` (operands: u8
    /// index into the method's parameter list, u32 absolute bytecode
    /// offset). Only parameters with a default can be missing.
    jump_if_arg_given,
    /// Pop `count` values and push a new Array of them, first-pushed first
    /// (operand: u16 count).
    build_array,
    /// Pop `count` key/value pairs (each key pushed before its value) and
    /// push a new Hash of them, in order (operand: u16 count). A non-scalar
    /// key reports `error.TypeMismatch`.
    build_hash,

    // -- Collections --
    //
    // Added for issue #215 (arrays, hashes and ranges from source). Array
    // and hash literals use `build_array`/`build_hash` above. An array
    // literal with a splat (`[*a, b]`) starts from the elements before the
    // first splat (`build_array`), then appends each splat with
    // `append_splat`, and each run of plain elements after one as a
    // `build_array` that `append_splat` spreads in. `x[i]` and `x[i] = v`
    // are ordinary `call_method`s of `[]` and `[]=`, which the VM handles
    // natively for Arrays, Hashes and Strings.

    /// Pop `end` then `start` and push a new Range from `start` to `end`
    /// (operand: u8 `exclusive`, set for `start...end`). `start` must be an
    /// Integer and `end` an Integer or `Float::INFINITY` (an endless
    /// range), as on the tree-walker; anything else reports
    /// `error.TypeMismatch`.
    build_range,
    /// Pop a value and spread it into the Array beneath it, which stays on
    /// the stack (no operand): an Array adds its elements, a Hash its
    /// `[key, value]` pairs, a Range its Integers, `nil` nothing, and any
    /// other value adds itself.
    append_splat,

    // -- Constants & Class Variables --
    //
    // Added for issue #217. A constant lives in the class or module whose
    // body defined it (`Class.constants`), or at the top level. A bare
    // constant is looked up from the running code's lexical class (its
    // "cref": the class whose body is running, or the class owning the
    // running method; blocks use their surrounding code's): first that
    // class and each enclosing class body out (`Class.lexical_parent`),
    // then the lexical class's ancestors, then the top level, then the
    // core classes and modules (`Integer`, `StandardError`, `Math`, ...),
    // which the VM creates on first use. Class variables live on a class
    // (`Class.class_variables`) and are found through the lexical class's
    // ancestors.

    /// Pop a value and bind it as the named constant in the lexical
    /// class's body, or at the top level (operand: u32 name-pool index).
    set_constant,
    /// Pop a class or module and push its constant `name` (operand: u32
    /// name-pool index): `Parent::Name`. Searches `Parent` and its
    /// ancestors, but not the top level (except for `::Name`, whose
    /// `Parent` is `Object`). Reports `error.TypeMismatch` if the popped
    /// value isn't a class or module, `error.UndefinedConstant` if the
    /// constant isn't found.
    push_scoped_constant,
    /// Push class variable `name` (operand: u32 name-pool index). Raises
    /// `NameError` if neither the lexical class nor its ancestors set it,
    /// and `RuntimeError` at the top level.
    push_class_var,
    /// Pop a value and store it as class variable `name` (operand: u32
    /// name-pool index), on the ancestor that already has it, or else on
    /// the lexical class. Raises `RuntimeError` at the top level.
    set_class_var,

    // -- Loops & Assignment --
    //
    // Added for issue #218. `&&`/`||`, `break`/`next`/`redo`, `case`/`when`
    // and `for` compile to jumps over existing opcodes; values a construct
    // keeps across its parts (a `case` subject, a `for` loop's position, a
    // compound assignment's receiver) live in hidden local slots. `===` is
    // an ordinary `call_method`.

    /// Pop a; push `~a` (Integers only, else `error.TypeMismatch`). No operand.
    bit_not,
    /// Store the current operand stack height, relative to the frame's
    /// base, as an Integer in local `slot` (operand: u16 slot). A loop that
    /// `break`/`next`/`redo` can leave runs it on entry.
    mark_stack,
    /// Cut the operand stack back to the height `mark_stack` stored in
    /// local `slot` (operand: u16 slot), dropping the temporaries a
    /// `break`/`next`/`redo` leaves from the middle of an expression.
    reset_stack,
    /// Pop a value and push the parts a multiple assignment gives its
    /// targets (operands: u8 `lefts`, u8 `has_rest`, u8 `rights`): an
    /// Array's elements, or else the value itself, split as
    /// `array.splitForTargets` does, missing ones `nil`, with a new Array of
    /// the middle ones for the splat. They're pushed so the first target's
    /// part is on top: rights (last first), the rest Array, then lefts
    /// (last first).
    destructure,

    // -- Pattern Matching --
    //
    // Added for issue #219 (`case`/`in`, `x in pattern`, `x => pattern`).
    // A pattern compiles to tests that jump to the clause's failure label,
    // which cuts the stack back with `reset_stack`. Value patterns (`1`,
    // `Integer`, `1..5`, `^x`) are ordinary `===` calls; bindings are
    // `set_local`s; array, find and hash patterns use the opcodes below.

    /// Pop a value and push the Array an array or find pattern matches it
    /// against (no operand): an Array itself; for an object whose class
    /// defines `deconstruct`, that method's result (it's called like
    /// `call_method`, so the result is pushed when it returns); else `nil`.
    deconstruct,
    /// Pop the keys argument (an Array of the pattern's keys, or `nil` for
    /// a pattern with `**rest`) and a value, and push the Hash a hash
    /// pattern matches the value against (no operand): a Hash itself; for
    /// an object whose class defines `deconstruct_keys`, that method's
    /// result for the keys; else `nil`.
    deconstruct_keys,
    /// Push whether the Array (or, with flag bit 1, Hash) on top of the
    /// stack, left in place, has `count` elements (or, with flag bit 0, at
    /// least `count`) (operands: u16 count, u8 flags). `nil` (nothing to
    /// match) pushes `false`; any other value raises `TypeError`, as a
    /// `deconstruct`/`deconstruct_keys` that returned the wrong type.
    match_length,
    /// Pop a key and look it up in the Hash beneath it, left in place (no
    /// operand): pushes the value and then `true` if it's there, else just
    /// `false`.
    match_key,
    /// Pop an Array of keys and push a copy of the Hash beneath it, left in
    /// place, without them (no operand): a hash pattern's `**rest`.
    hash_except,
    /// Pop `drop_end` and `start` (Integers) and an Array, and push a new
    /// Array of its elements from `start` up to `len - drop_end` (no
    /// operand): an array pattern's `*rest`, a find pattern's `*pre` and
    /// `*post`.
    slice_array,

    // -- Super --
    //
    // Added for issue #220.

    /// Call the next definition up of the running method (operands: u8
    /// `argc`, u8 `flags`), with `self` beneath its `argc` arguments, as
    /// `call_method` lays them out. Lookup starts after the class or module
    /// that defined the method (its `UserFunction.owner`), through included
    /// modules and the superclass chain; for a class method, through the
    /// superclasses' class methods. Flag bit 0: a block is on top of the
    /// stack, passed instead of the method's own block. Flag bit 1
    /// (implicit `super`): `argc` is 0 and the arguments are the current
    /// values of the method's parameters. Run inside a block, it acts for
    /// the method the block was written in.
    invoke_super,

    // -- Run-time evaluation (issue #227) --

    /// Tell the `call_method` right after it (operand: u32 constant-pool
    /// index of a string) which local variables are in scope there, for
    /// the calls that evaluate code at run time (`eval`, `binding`,
    /// `instance_eval`, `class_eval`, `local_variables`). The string lists
    /// the scopes innermost first, separated by `scope_separator`, each
    /// its variables' names in slot order, separated by `name_separator`.
    /// No stack effect, and ignored by every other call.
    scope_hint,

    // -- `break` in a block --

    /// Pop a value and end the call the running block was passed to, with
    /// that value as the call's result. It raises a `BreakSignal` that the
    /// call's `push_handler BREAK_CLASS` catches (no operand).
    break_block,
    /// Pop the `BreakSignal` a `BREAK_CLASS` handler caught and push its
    /// value (no operand).
    break_value,
    /// Pop a value and return it from the method the running block was
    /// written in (`return` in a block): it raises a `ReturnSignal` that
    /// the method's `push_handler RETURN_CLASS` catches (no operand).
    return_method,

    // -- Splat in call arguments (issue #238) --

    /// Pop an Array of the call's arguments and push its elements, so the
    /// `call_method`/`call_method_block` right after it takes its argument
    /// count from the Array instead of its operand (no operand). A block
    /// closure, if any, is pushed after this.
    spread_args,
};

/// `invoke_super` flag: a block literal is on top of the stack.
pub const SUPER_HAS_BLOCK: u8 = 1;
/// `invoke_super` flag: forward the method's own arguments (bare `super`).
pub const SUPER_FORWARD: u8 = 2;

/// `call_method`/`call_method_block` argc flag: the call has no explicit
/// receiver (`foo(1)`, not `x.foo(1)`), so a `nil` receiver is the
/// top-level object, which a `NoMethodError` names `main`. The argc itself
/// is the low 7 bits, so a call passes at most `MAX_CALL_ARGS` arguments.
pub const IMPLICIT_SELF: u8 = 0x80;
/// The most arguments a `call_method` can pass (see `IMPLICIT_SELF`).
pub const MAX_CALL_ARGS: usize = IMPLICIT_SELF - 1;

/// `push_handler` class-pool index meaning "matches any exception", used
/// for `ensure` and for the compiler's `rescue` dispatch. Reserves the very
/// last constant-pool index (`ConstantPool.max_constants` stops short of it).
pub const CATCH_ALL_CLASS: u32 = std.math.maxInt(u32);
/// `push_handler` class-pool index for the handler of a call whose block
/// has a `break`: it catches only the `break_block` that ends that call.
/// Also reserved.
pub const BREAK_CLASS: u32 = std.math.maxInt(u32) - 1;
/// `push_handler` class-pool index for the handler a method with a
/// `return` in a block registers at its start: it catches only the
/// `return_method` that returns from that call. Also reserved.
pub const RETURN_CLASS: u32 = std.math.maxInt(u32) - 2;

/// Width of a single operand value.
pub const OperandKind = enum {
    u8,
    u16,
    /// An absolute bytecode offset (jump or handler target).
    u32,
    /// A constant-pool index (also four bytes, big-endian).
    pool,
};

/// Operand layout for each opcode, in the order operands are encoded
/// immediately after the opcode byte. Empty for opcodes with no operands.
pub fn operands(op: OpCode) []const OperandKind {
    return switch (op) {
        .push_const,
        .push_global,
        .set_global,
        .get_ivar,
        .set_ivar,
        => &.{.pool},

        .push_local,
        .set_local,
        => &.{.u16},

        .jump,
        .jump_if_false,
        .jump_if_true,
        => &.{.u32}, // absolute target

        .yield_op, .build_exception => &.{.u8},
        .build_array, .build_hash => &.{.u16},
        .build_range => &.{.u8}, // exclusive
        .jump_if_arg_given => &.{ .u8, .u32 }, // param, target

        .call => &.{ .u8, .u8 }, // argc, has_block
        .invoke_super => &.{ .u8, .u8 }, // argc, flags
        .call_method, .call_method_block => &.{ .pool, .u8 }, // name_idx, argc
        .push_upvalue, .set_upvalue => &.{ .u8, .u16 }, // depth, slot

        .push_handler => &.{ .pool, .u32 }, // class_idx, handler_ip

        .define_module,
        .exec_class_body,
        .push_constant,
        .set_constant,
        .push_scoped_constant,
        .push_class_var,
        .set_class_var,
        => &.{.pool},

        .mark_stack, .reset_stack => &.{.u16}, // slot
        .scope_hint => &.{.pool}, // constant index
        .match_length => &.{ .u16, .u8 }, // count, flags
        .destructure => &.{ .u8, .u8, .u8 }, // lefts, has_rest, rights

        .define_class => &.{ .pool, .u8 }, // name_idx, has_superclass
        .define_method => &.{ .pool, .u8 }, // func_idx, singleton
        .define_singleton_on => &.{.pool}, // func_idx

        .push_self,
        .push_nil,
        .push_true,
        .push_false,
        .pop,
        .dup,
        .swap,
        .add,
        .sub,
        .mul,
        .div,
        .mod,
        .pow,
        .negate,
        .eq,
        .neq,
        .lt,
        .gt,
        .leq,
        .geq,
        .and_op,
        .or_op,
        .not_op,
        .bit_and,
        .bit_or,
        .bit_xor,
        .lshift,
        .rshift,
        .return_op,
        .return_block,
        .raise,
        .pop_handler,
        .retry_op,
        .block_given,
        .match_exception,
        .append_splat,
        .spread_args,
        .bit_not,
        .deconstruct,
        .deconstruct_keys,
        .match_key,
        .hash_except,
        .slice_array,
        .break_block,
        .break_value,
        .return_method,
        => &.{},
    };
}

/// Separates the scopes of a `scope_hint` string, innermost first.
pub const scope_separator: u8 = 0x1e;
/// Separates the variable names of one scope in a `scope_hint` string.
pub const name_separator: u8 = 0x1f;

/// Debug mnemonic for an opcode (its Zig enum tag name, e.g. "push_const").
pub fn mnemonic(op: OpCode) []const u8 {
    return @tagName(op);
}

test "mnemonic: every opcode maps to a non-empty name" {
    for (std.meta.tags(OpCode)) |op| {
        try std.testing.expect(mnemonic(op).len > 0);
    }
}

test "mnemonic: spot check" {
    try std.testing.expectEqualStrings("push_const", mnemonic(.push_const));
    try std.testing.expectEqualStrings("call_method", mnemonic(.call_method));
    try std.testing.expectEqualStrings("return_block", mnemonic(.return_block));
}

test "operands: no-operand opcodes" {
    try std.testing.expectEqual(@as(usize, 0), operands(.push_nil).len);
    try std.testing.expectEqual(@as(usize, 0), operands(.add).len);
}

test "operands: single pool index operand" {
    const kinds = operands(.push_const);
    try std.testing.expectEqual(@as(usize, 1), kinds.len);
    try std.testing.expectEqual(OperandKind.pool, kinds[0]);
    try std.testing.expectEqual(OperandKind.u16, operands(.push_local)[0]);
}

test "operands: call takes two u8 operands" {
    const kinds = operands(.call);
    try std.testing.expectEqualSlices(OperandKind, &.{ .u8, .u8 }, kinds);
}

test "operands: call_method takes a pool name index and u8 argc" {
    const kinds = operands(.call_method);
    try std.testing.expectEqualSlices(OperandKind, &.{ .pool, .u8 }, kinds);
}

test "opcode fits in one byte and every variant has an operand layout" {
    try std.testing.expectEqual(@as(usize, @sizeOf(OpCode)), 1);
    for (std.meta.tags(OpCode)) |op| {
        _ = operands(op);
    }
}

test "instruction count: 43 opcodes transcribed from fola_plan.md's Week 9 spec" {
    try std.testing.expectEqual(@as(usize, 43), std.meta.fields(OpCode).len - 39);
}

test "instruction count: 4 exception-handling opcodes added for Week 11" {
    try std.testing.expectEqual(@as(usize, 47), std.meta.fields(OpCode).len - 35);
}

test "instruction count: 5 class/module opcodes added for issue #209" {
    try std.testing.expectEqual(@as(usize, 52), std.meta.fields(OpCode).len - 30);
}

test "instruction count: 6 block/exception opcodes added for issue #211" {
    try std.testing.expectEqual(@as(usize, 58), std.meta.fields(OpCode).len - 24);
}

test "instruction count: 3 parameter opcodes added for issue #212" {
    try std.testing.expectEqual(@as(usize, 61), std.meta.fields(OpCode).len - 21);
}

test "instruction count: 2 collection opcodes added for issue #215" {
    try std.testing.expectEqual(@as(usize, 63), std.meta.fields(OpCode).len - 19);
}

test "instruction count: 4 constant/class-variable opcodes added for issue #217" {
    try std.testing.expectEqual(@as(usize, 67), std.meta.fields(OpCode).len - 15);
}

test "instruction count: 4 loop/assignment opcodes added for issue #218" {
    try std.testing.expectEqual(@as(usize, 71), std.meta.fields(OpCode).len - 11);
}

test "instruction count: 6 pattern-matching opcodes added for issue #219" {
    try std.testing.expectEqual(@as(usize, 77), std.meta.fields(OpCode).len - 5);
}

test "instruction count: 1 super opcode added for issue #220" {
    try std.testing.expectEqual(@as(usize, 78), std.meta.fields(OpCode).len - 4);
}

test "instruction count: 1 scope_hint opcode added for issue #227" {
    try std.testing.expectEqual(@as(usize, 79), std.meta.fields(OpCode).len - 3);
}

test "instruction count: 3 opcodes for break and return in a block added for issue #214" {
    try std.testing.expectEqual(@as(usize, 82), std.meta.fields(OpCode).len);
}

test "operands: invoke_super takes a u8 argc and u8 flags" {
    try std.testing.expectEqualSlices(OperandKind, &.{ .u8, .u8 }, operands(.invoke_super));
}

test "operands: match_length takes a u16 count and u8 flags; the other pattern opcodes none" {
    try std.testing.expectEqualSlices(OperandKind, &.{ .u16, .u8 }, operands(.match_length));
    for ([_]OpCode{ .deconstruct, .deconstruct_keys, .match_key, .hash_except, .slice_array }) |op| {
        try std.testing.expectEqual(@as(usize, 0), operands(op).len);
    }
}

test "operands: stack marks take a u16 slot; destructure three u8 counts" {
    try std.testing.expectEqualSlices(OperandKind, &.{.u16}, operands(.mark_stack));
    try std.testing.expectEqualSlices(OperandKind, &.{.u16}, operands(.reset_stack));
    try std.testing.expectEqualSlices(OperandKind, &.{ .u8, .u8, .u8 }, operands(.destructure));
    try std.testing.expectEqual(@as(usize, 0), operands(.bit_not).len);
}

test "operands: constant and class variable opcodes take a pool name index" {
    for ([_]OpCode{ .set_constant, .push_scoped_constant, .push_class_var, .set_class_var }) |op| {
        try std.testing.expectEqualSlices(OperandKind, &.{.pool}, operands(op));
    }
}

test "operands: build_range takes a u8 exclusive flag; append_splat takes none" {
    try std.testing.expectEqualSlices(OperandKind, &.{.u8}, operands(.build_range));
    try std.testing.expectEqual(@as(usize, 0), operands(.append_splat).len);
}

test "operands: jump_if_arg_given takes a u8 param index and u32 target" {
    try std.testing.expectEqualSlices(OperandKind, &.{ .u8, .u32 }, operands(.jump_if_arg_given));
    try std.testing.expectEqualSlices(OperandKind, &.{.u16}, operands(.build_array));
    try std.testing.expectEqualSlices(OperandKind, &.{.u16}, operands(.build_hash));
}

test "operands: upvalue access takes a u8 depth and u16 slot" {
    try std.testing.expectEqualSlices(OperandKind, &.{ .u8, .u16 }, operands(.push_upvalue));
    try std.testing.expectEqualSlices(OperandKind, &.{ .u8, .u16 }, operands(.set_upvalue));
    try std.testing.expectEqualSlices(OperandKind, &.{ .pool, .u8 }, operands(.call_method_block));
}

test "operands: define_class and define_method take a pool index and a u8 flag" {
    try std.testing.expectEqualSlices(OperandKind, &.{ .pool, .u8 }, operands(.define_class));
    try std.testing.expectEqualSlices(OperandKind, &.{ .pool, .u8 }, operands(.define_method));
    try std.testing.expectEqualSlices(OperandKind, &.{.pool}, operands(.exec_class_body));
}

test "operands: push_handler takes a pool class index and u32 handler offset" {
    const kinds = operands(.push_handler);
    try std.testing.expectEqualSlices(OperandKind, &.{ .pool, .u32 }, kinds);
}

test "operands: raise/pop_handler/retry_op take no operands" {
    try std.testing.expectEqual(@as(usize, 0), operands(.raise).len);
    try std.testing.expectEqual(@as(usize, 0), operands(.pop_handler).len);
    try std.testing.expectEqual(@as(usize, 0), operands(.retry_op).len);
}
