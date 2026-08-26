//! AST -> bytecode compiler for the Fola VM.
//!
//! Walks the Fola AST (`ast.zig`) and emits instructions from the opcode
//! set defined in `vm/instructions.zig` into a `Chunk` (bytecode buffer +
//! constant pool). This is a compiler only — no VM execution loop lives
//! here (see `fola_plan.md` Weeks 10-11).
//!
//! Scope: literals, binary/unary operators, local variables, method calls
//! (no blocks yet), and `if`/`unless`/`while` control flow. Everything else
//! (`def`, `class_def`, ivars, globals, blocks, multi-assignment, etc.)
//! compiles to `error.UnsupportedNode` until later weeks add the rest of
//! the pipeline (function chunks, upvalues, a real VM).

const std = @import("std");
const ast = @import("ast");
const instructions = @import("instructions");
const value = @import("value");
const constant_pool = @import("constant_pool");

const OpCode = instructions.OpCode;
const Value = value.Value;
const ConstantPool = constant_pool.ConstantPool;

/// Errors the compiler can produce while lowering AST to bytecode.
pub const CompileError = error{
    OutOfMemory,
    /// An AST node kind this compiler does not yet lower (e.g. `def`, ivars,
    /// blocks passed to calls, bitwise-not).
    UnsupportedNode,
    /// The constant pool (or method-name pool, which shares it) exceeded
    /// `u16` addressable slots.
    TooManyConstants,
    /// The locals table exceeded `u16` addressable slots.
    TooManyLocals,
    /// A jump's forward/backward distance did not fit in a `u16` offset.
    JumpTooFar,
    /// A local variable was read before ever being declared in this scope.
    UndefinedVariable,
};

/// Compiled bytecode: a flat instruction stream plus the constant pool
/// `push_const`/`call_method` index into.
pub const Chunk = struct {
    code: std.ArrayListUnmanaged(u8) = .empty,
    constants: ConstantPool = .{},

    pub fn deinit(self: *Chunk, allocator: std.mem.Allocator) void {
        self.code.deinit(allocator);
        self.constants.deinit(allocator);
    }
};

/// Lowers a Fola AST into a `Chunk`. Holds a flat (non-nested) locals table,
/// since this compiler does not yet compile `def` bodies into their own
/// function chunks — all input is compiled as one top-level scope.
pub const Compiler = struct {
    allocator: std.mem.Allocator,
    chunk: Chunk = .{},
    locals: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Top-level `def`s compiled so far, mapping name -> the constant-pool
    /// index of its `.function` constant. Lets a later call to that name
    /// resolve directly to a `push_const` + `call` (bypassing the
    /// name-dispatch `call_method` path) instead of unresolved method
    /// dispatch, which this compiler doesn't implement yet.
    top_level_functions: std.StringHashMapUnmanaged(u16) = .empty,

    pub fn init(allocator: std.mem.Allocator) Compiler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Compiler) void {
        self.chunk.deinit(self.allocator);
        self.locals.deinit(self.allocator);
        self.top_level_functions.deinit(self.allocator);
    }

    //--------------------------------------------------------------------
    // Emission helpers
    //--------------------------------------------------------------------

    fn emitByte(self: *Compiler, byte: u8) CompileError!void {
        try self.chunk.code.append(self.allocator, byte);
    }

    fn emitOp(self: *Compiler, op: OpCode) CompileError!void {
        try self.emitByte(@intFromEnum(op));
    }

    fn emitU16(self: *Compiler, v: u16) CompileError!void {
        try self.emitByte(@intCast((v >> 8) & 0xff));
        try self.emitByte(@intCast(v & 0xff));
    }

    /// Adds `v` to the constant pool, returning its index. Strings and
    /// symbols (which cover method names) are interned by `ConstantPool`.
    fn addConstant(self: *Compiler, v: Value) CompileError!u16 {
        return switch (v) {
            .integer => |i| self.chunk.constants.addInteger(self.allocator, i),
            .float => |f| self.chunk.constants.addFloat(self.allocator, f),
            .string => |s| self.chunk.constants.addString(self.allocator, s),
            .symbol => |s| self.chunk.constants.addSymbol(self.allocator, s),
            else => unreachable, // compiler never adds other Value kinds as constants
        };
    }

    /// Emits `push_const` for `v`, adding it to the constant pool first.
    fn emitConstant(self: *Compiler, v: Value) CompileError!void {
        const idx = try self.addConstant(v);
        try self.emitOp(.push_const);
        try self.emitU16(idx);
    }

    /// Emits `op` followed by a two-byte placeholder operand, returning the
    /// placeholder's byte offset so it can be backpatched via `patchJump`.
    fn emitJump(self: *Compiler, op: OpCode) CompileError!usize {
        try self.emitOp(op);
        const offset = self.chunk.code.items.len;
        try self.emitU16(0); // placeholder, backpatched by patchJump
        return offset;
    }

    /// Backpatches the two-byte placeholder at `offset` (as written by
    /// `emitJump`) to the current end of the code buffer.
    fn patchJump(self: *Compiler, offset: usize) CompileError!void {
        const target = self.chunk.code.items.len;
        if (target > std.math.maxInt(u16)) return error.JumpTooFar;
        const target16: u16 = @intCast(target);
        self.chunk.code.items[offset] = @intCast((target16 >> 8) & 0xff);
        self.chunk.code.items[offset + 1] = @intCast(target16 & 0xff);
    }

    //--------------------------------------------------------------------
    // Locals
    //--------------------------------------------------------------------

    fn resolveLocal(self: *Compiler, name: []const u8) ?u16 {
        for (self.locals.items, 0..) |local, i| {
            if (std.mem.eql(u8, local, name)) return @intCast(i);
        }
        return null;
    }

    /// Returns the slot for `name`, declaring a new one if this is the
    /// first assignment seen in this scope.
    fn declareLocal(self: *Compiler, name: []const u8) CompileError!u16 {
        if (self.resolveLocal(name)) |slot| return slot;
        if (self.locals.items.len > std.math.maxInt(u16)) return error.TooManyLocals;
        const slot: u16 = @intCast(self.locals.items.len);
        try self.locals.append(self.allocator, name);
        return slot;
    }

    //--------------------------------------------------------------------
    // Compilation entry points
    //--------------------------------------------------------------------

    /// Compiles a whole program (or any statement-list node) into `self.chunk`.
    pub fn compileProgram(self: *Compiler, node: ast.Node) CompileError!void {
        switch (node) {
            .program => |n| try self.compileStatements(n.statements),
            .statements => |n| try self.compileStatements(n.statements),
            else => try self.compileStatements(&[_]ast.Node{node}),
        }
    }

    /// Compiles a statement list, discarding the value of every statement
    /// but the last (`pop` after each non-final statement) so only the
    /// block's final expression value remains on the stack.
    ///
    /// A statement that declares a brand-new local is the exception: since
    /// locals live directly in the operand stack (see `vm.zig`'s module
    /// doc), that statement's leftover value on top of the stack *is* the
    /// local's permanent storage slot, not a discardable temporary — popping
    /// it would erase the local. Comparing `self.locals`'s length before and
    /// after the statement detects this (a plain reassignment of an
    /// already-declared local doesn't grow it, and still gets popped, since
    /// `compileLocalWrite`'s `dup` leaves a genuine spare copy above it).
    fn compileStatements(self: *Compiler, statements: []const ast.Node) CompileError!void {
        if (statements.len == 0) {
            try self.emitOp(.push_nil);
            return;
        }
        for (statements, 0..) |stmt, i| {
            const locals_before = self.locals.items.len;
            try self.compileNode(stmt);
            const declared_new_local = self.locals.items.len > locals_before;
            if (i != statements.len - 1 and !declared_new_local) try self.emitOp(.pop);
        }
    }

    fn compileNode(self: *Compiler, node: ast.Node) CompileError!void {
        switch (node) {
            .program => |n| try self.compileStatements(n.statements),
            .statements => |n| try self.compileStatements(n.statements),

            .integer_literal => |n| try self.emitConstant(.{ .integer = n.value }),
            .float_literal => |n| try self.emitConstant(.{ .float = n.value }),
            .string_literal => |n| try self.emitConstant(.{ .string = n.value }),
            .symbol_literal => |n| try self.emitConstant(.{ .symbol = n.value }),
            .true_literal => try self.emitOp(.push_true),
            .false_literal => try self.emitOp(.push_false),
            .nil_literal => try self.emitOp(.push_nil),

            .binary => |n| try self.compileBinary(n),
            .unary => |n| try self.compileUnary(n),

            .local_variable_read => |n| try self.compileLocalRead(n),
            .local_variable_write => |n| try self.compileLocalWrite(n),

            .call => |n| try self.compileCall(n),
            .def => |n| try self.compileDef(n),

            .if_node => |n| try self.compileIf(n),
            .unless_node => |n| try self.compileUnless(n),
            .while_node => |n| try self.compileWhile(n),

            else => return error.UnsupportedNode,
        }
    }

    fn compileBinary(self: *Compiler, n: *ast.BinaryNode) CompileError!void {
        try self.compileNode(n.left);
        try self.compileNode(n.right);
        try self.emitOp(binOpCode(n.op));
    }

    fn compileUnary(self: *Compiler, n: *ast.UnaryNode) CompileError!void {
        const op: OpCode = switch (n.op) {
            .neg => .negate,
            .not => .not_op,
            // No bitwise-not opcode exists yet in the ISA (instructions.zig);
            // flag as unsupported rather than silently mis-compiling.
            .bitwise_not => return error.UnsupportedNode,
        };
        try self.compileNode(n.operand);
        try self.emitOp(op);
    }

    fn compileLocalRead(self: *Compiler, n: *ast.LocalVariableReadNode) CompileError!void {
        const slot = self.resolveLocal(n.name) orelse return error.UndefinedVariable;
        try self.emitOp(.push_local);
        try self.emitU16(slot);
    }

    fn compileLocalWrite(self: *Compiler, n: *ast.LocalVariableWriteNode) CompileError!void {
        const slot = try self.declareLocal(n.name);
        try self.compileNode(n.value);
        // Assignment is itself an expression in Ruby: dup so a copy survives
        // `set_local`'s pop and remains as this node's value.
        try self.emitOp(.dup);
        try self.emitOp(.set_local);
        try self.emitU16(slot);
    }

    fn compileCall(self: *Compiler, n: *ast.CallNode) CompileError!void {
        // call_method has no has_block operand slot yet; blocks need real
        // closure/upvalue support that doesn't exist in this ISA revision.
        if (n.block != null) return error.UnsupportedNode;

        // A bare call to an already-compiled top-level `def` resolves
        // directly to its function constant (`call`), rather than going
        // through name-based `call_method` dispatch (which this compiler
        // doesn't implement beyond the `puts`/`print` builtins).
        if (n.receiver == null) {
            if (self.top_level_functions.get(n.method)) |func_idx| {
                if (n.args.len > std.math.maxInt(u8)) return error.UnsupportedNode;
                try self.emitOp(.push_const);
                try self.emitU16(func_idx);
                for (n.args) |arg| try self.compileNode(arg);
                try self.emitOp(.call);
                try self.emitByte(@intCast(n.args.len));
                try self.emitByte(0); // has_block
                return;
            }
        }

        if (n.receiver) |receiver| {
            try self.compileNode(receiver);
        } else {
            // Bare calls are implicit-self method calls in Ruby.
            try self.emitOp(.push_self);
        }
        for (n.args) |arg| try self.compileNode(arg);

        if (n.args.len > std.math.maxInt(u8)) return error.UnsupportedNode;
        const name_idx = try self.addConstant(.{ .symbol = n.method });
        try self.emitOp(.call_method);
        try self.emitU16(name_idx);
        try self.emitByte(@intCast(n.args.len));
    }

    /// Compiles a top-level `def name(params) body end`. The body is
    /// emitted inline in the same chunk, guarded by a `jump` so normal
    /// top-level execution steps over it, and closed off with an explicit
    /// `return_op` so the VM's `call` opcode has a fixed entry point to jump
    /// to. Params get their own fresh locals table (slots 0..params.len-1)
    /// so the function's locals don't collide with the enclosing scope's.
    ///
    /// Only plain required (`positional`, no default) params are supported;
    /// singleton defs (`def self.foo`), defaults, splats, keywords, and
    /// blocks are out of scope for this ISA revision.
    fn compileDef(self: *Compiler, n: *ast.DefNode) CompileError!void {
        if (n.kind != .instance) return error.UnsupportedNode;
        for (n.params) |p| {
            if (p.kind != .positional or p.default_value != null) return error.UnsupportedNode;
        }
        if (n.params.len > std.math.maxInt(u8)) return error.UnsupportedNode;

        const skip_jump = try self.emitJump(.jump);
        const start_ip = self.chunk.code.items.len;

        // Registered before the body compiles (rather than after, as the
        // constant itself is still filled in below) so a call to this name
        // from inside its own body -- direct self-recursion, e.g.
        // `factorial` calling `factorial` -- resolves through the fast
        // `push_const`/`call` path in `compileCall` instead of falling
        // through to `call_method`, which this compiler only wires up for
        // a handful of builtins and would misresolve at top level (no
        // class/`self` backs a plain top-level function name).
        const func_idx = try self.chunk.constants.addFunction(self.allocator, .{
            .name = n.name,
            .params = n.params,
            .body = undefined, // interpreted only by the tree-walker; the VM jumps to bytecode_start
            .bytecode_start = start_ip,
        });
        try self.top_level_functions.put(self.allocator, n.name, func_idx);

        const saved_locals = self.locals;
        self.locals = .empty;
        defer {
            self.locals.deinit(self.allocator);
            self.locals = saved_locals;
        }
        for (n.params) |p| _ = try self.declareLocal(p.name);

        try self.compileNode(n.body);
        try self.emitOp(.return_op);

        try self.patchJump(skip_jump);

        // `def` is itself an expression in Ruby, evaluating to a symbol of
        // the method name.
        try self.emitConstant(.{ .symbol = n.name });
    }

    fn compileIf(self: *Compiler, n: *ast.IfNode) CompileError!void {
        var end_jumps: std.ArrayListUnmanaged(usize) = .empty;
        defer end_jumps.deinit(self.allocator);

        try self.compileNode(n.condition);
        var next_jump = try self.emitJump(.jump_if_false);
        try self.compileNode(n.then_branch);
        try end_jumps.append(self.allocator, try self.emitJump(.jump));
        try self.patchJump(next_jump);

        for (n.elsif_branches) |branch| {
            try self.compileNode(branch.condition);
            next_jump = try self.emitJump(.jump_if_false);
            try self.compileNode(branch.body);
            try end_jumps.append(self.allocator, try self.emitJump(.jump));
            try self.patchJump(next_jump);
        }

        if (n.else_branch) |else_branch| {
            try self.compileNode(else_branch);
        } else {
            try self.emitOp(.push_nil);
        }

        for (end_jumps.items) |offset| try self.patchJump(offset);
    }

    fn compileUnless(self: *Compiler, n: *ast.UnlessNode) CompileError!void {
        try self.compileNode(n.condition);
        const else_jump = try self.emitJump(.jump_if_true);
        try self.compileNode(n.then_branch);
        const end_jump = try self.emitJump(.jump);
        try self.patchJump(else_jump);

        if (n.else_branch) |else_branch| {
            try self.compileNode(else_branch);
        } else {
            try self.emitOp(.push_nil);
        }

        try self.patchJump(end_jump);
    }

    fn compileWhile(self: *Compiler, n: *ast.WhileNode) CompileError!void {
        const loop_start = self.chunk.code.items.len;
        try self.compileNode(n.condition);
        const end_jump = try self.emitJump(.jump_if_false);

        try self.compileNode(n.body);
        try self.emitOp(.pop); // discard each iteration's body value

        if (loop_start > std.math.maxInt(u16)) return error.JumpTooFar;
        try self.emitOp(.jump);
        try self.emitU16(@intCast(loop_start));

        try self.patchJump(end_jump);
        try self.emitOp(.push_nil); // `while` evaluates to nil, matching Ruby
    }
};

fn binOpCode(op: ast.BinOp) OpCode {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .pow => .pow,
        .eq => .eq,
        .neq => .neq,
        .lt => .lt,
        .gt => .gt,
        .leq => .leq,
        .geq => .geq,
        .and_ => .and_op,
        .or_ => .or_op,
        .bitwise_and => .bit_and,
        .bitwise_or => .bit_or,
        .bitwise_xor => .bit_xor,
        .lshift => .lshift,
        .rshift => .rshift,
    };
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "literal: integer compiles to a single push_const" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    try c.compileProgram(ast.makeInteger(arena, 42));

    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_const), 0x00, 0x00,
    }, c.chunk.code.items);
    try testing.expectEqual(@as(usize, 1), c.chunk.constants.count());
    try testing.expectEqual(@as(i64, 42), c.chunk.constants.get(0).integer);
}

test "acceptance: \"1 + 2\" compiles to push_const, push_const, add" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const expr = ast.makeBinary(arena, .add, ast.makeInteger(arena, 1), ast.makeInteger(arena, 2));
    try c.compileProgram(expr);

    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_const), 0x00, 0x00,
        @intFromEnum(OpCode.push_const), 0x00, 0x01,
        @intFromEnum(OpCode.add),
    }, c.chunk.code.items);
    try testing.expectEqual(@as(usize, 2), c.chunk.constants.count());
    try testing.expectEqual(@as(i64, 1), c.chunk.constants.get(0).integer);
    try testing.expectEqual(@as(i64, 2), c.chunk.constants.get(1).integer);
}

test "singleton literals emit their dedicated no-operand opcodes" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const statements = arena.alloc(ast.Node, 3);
    statements[0] = ast.makeTrue(arena);
    statements[1] = ast.makeFalse(arena);
    statements[2] = ast.makeNil(arena);
    try c.compileProgram(ast.makeProgram(arena, statements));

    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_true), @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_false), @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_nil),
    }, c.chunk.code.items);
    try testing.expectEqual(@as(usize, 0), c.chunk.constants.count());
}

test "local variable: write then read resolves to the same slot" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const statements = arena.alloc(ast.Node, 2);
    statements[0] = ast.makeLocalVarWrite(arena, "x", ast.makeInteger(arena, 9));
    statements[1] = ast.makeLocalVarRead(arena, "x");
    try c.compileProgram(ast.makeProgram(arena, statements));

    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_const), 0x00, 0x00,
        @intFromEnum(OpCode.dup),
        @intFromEnum(OpCode.set_local), 0x00, 0x00,
        @intFromEnum(OpCode.push_local), 0x00, 0x00,
    }, c.chunk.code.items);
}

test "reading an undeclared local reports UndefinedVariable" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    try testing.expectError(
        error.UndefinedVariable,
        c.compileProgram(ast.makeLocalVarRead(arena, "missing")),
    );
}

test "bare call compiles with an implicit push_self receiver" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const args = arena.alloc(ast.Node, 1);
    args[0] = ast.makeInteger(arena, 5);
    try c.compileProgram(ast.makeCall(arena, null, "puts", args, null));

    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_self),
        @intFromEnum(OpCode.push_const), 0x00, 0x00,
        @intFromEnum(OpCode.call_method), 0x00, 0x01, 0x01,
    }, c.chunk.code.items);
    try testing.expectEqualStrings("puts", c.chunk.constants.get(1).symbol);
}

test "a call carrying a block is unsupported (no has_block operand in this ISA)" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const block = ast.makeNil(arena);
    try testing.expectError(
        error.UnsupportedNode,
        c.compileProgram(ast.makeCall(arena, null, "each", &.{}, block)),
    );
}

test "if/else: false branch jumps over the then-branch to the else-branch" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const node = ast.makeIf(
        arena,
        ast.makeTrue(arena),
        ast.makeInteger(arena, 1),
        &.{},
        ast.makeInteger(arena, 2),
    );
    try c.compileProgram(node);

    // push_true; jump_if_false -> else; push_const 1; jump -> end; else: push_const 2
    const code = c.chunk.code.items;
    try testing.expectEqual(@intFromEnum(OpCode.push_true), code[0]);
    try testing.expectEqual(@intFromEnum(OpCode.jump_if_false), code[1]);
    const else_target = (@as(u16, code[2]) << 8) | code[3];
    try testing.expectEqual(@intFromEnum(OpCode.push_const), code[4]);
    try testing.expectEqual(@intFromEnum(OpCode.jump), code[7]);
    const end_target = (@as(u16, code[8]) << 8) | code[9];
    try testing.expectEqual(@as(usize, else_target), 10);
    try testing.expectEqual(@intFromEnum(OpCode.push_const), code[10]);
    try testing.expectEqual(@as(usize, end_target), code.len);
    try testing.expectEqual(@as(i64, 1), c.chunk.constants.get(0).integer);
    try testing.expectEqual(@as(i64, 2), c.chunk.constants.get(1).integer);
}

test "while: condition re-checked each iteration, body value discarded, loop yields nil" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    try c.compileProgram(ast.makeWhile(arena, ast.makeFalse(arena), ast.makeInteger(arena, 1)));

    const code = c.chunk.code.items;
    // loop_start: push_false; jump_if_false -> end
    try testing.expectEqual(@intFromEnum(OpCode.push_false), code[0]);
    try testing.expectEqual(@intFromEnum(OpCode.jump_if_false), code[1]);
    // body: push_const 0; pop; jump loop_start(0)
    try testing.expectEqual(@intFromEnum(OpCode.push_const), code[4]);
    try testing.expectEqual(@intFromEnum(OpCode.pop), code[7]);
    try testing.expectEqual(@intFromEnum(OpCode.jump), code[8]);
    const back_target = (@as(u16, code[9]) << 8) | code[10];
    try testing.expectEqual(@as(usize, 0), back_target);
    try testing.expectEqual(@intFromEnum(OpCode.push_nil), code[code.len - 1]);
}

test "e2e: \"1 + 2\" parsed through prism compiles to the same bytecode" {
    const gpa = testing.allocator;
    const prism = @import("prism.zig");
    const translator = @import("translator.zig");
    const source = "1 + 2\n";

    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const fola_node = translator.translate(&trans, root);
    try testing.expect(!trans.hasErrors());

    var c = Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(fola_node);

    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_const), 0x00, 0x00,
        @intFromEnum(OpCode.push_const), 0x00, 0x01,
        @intFromEnum(OpCode.add),
    }, c.chunk.code.items);
}

test "leak stress: a long statement list of arithmetic compiles without leaking" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const n: usize = 2000;
    const statements = arena.alloc(ast.Node, n);
    for (0..n) |i| {
        statements[i] = ast.makeBinary(
            arena,
            .add,
            ast.makeInteger(arena, @intCast(i)),
            ast.makeInteger(arena, 1),
        );
    }
    try c.compileProgram(ast.makeProgram(arena, statements));
    try testing.expectEqual(@as(usize, 2 * n), c.chunk.constants.count());
}

test "interning: repeated string/symbol literals reuse the same constant slot" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const statements = arena.alloc(ast.Node, 4);
    statements[0] = ast.makeString(arena, "x");
    statements[1] = ast.makeString(arena, "x");
    statements[2] = ast.makeInteger(arena, 1);
    statements[3] = ast.makeInteger(arena, 1);
    try c.compileProgram(ast.makeProgram(arena, statements));

    // Two identical strings intern to one slot; two identical integers do not.
    try testing.expectEqual(@as(usize, 3), c.chunk.constants.count());
    try testing.expectEqualStrings("x", c.chunk.constants.get(0).string);
    try testing.expectEqual(@as(i64, 1), c.chunk.constants.get(1).integer);
    try testing.expectEqual(@as(i64, 1), c.chunk.constants.get(2).integer);

    const code = c.chunk.code.items;
    // push_const 0 (x); pop; push_const 0 (x, interned); pop;
    // push_const 1 (1); pop; push_const 2 (1)
    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_const), 0x00, 0x00,
        @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_const), 0x00, 0x00,
        @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_const), 0x00, 0x01,
        @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_const), 0x00, 0x02,
    }, code);
}
