//! AST -> bytecode compiler for the Fola VM.
//!
//! Walks the Fola AST (`ast.zig`) and emits instructions from the opcode
//! set defined in `vm/instructions.zig` into a `Chunk` (bytecode buffer +
//! constant pool), which `vm/vm.zig` executes.
//!
//! Scope: literals (including array and hash literals, with `*splat`
//! elements, and ranges), indexing (`x[i]`, `x[i] = v`), binary/unary
//! operators, short-circuit `&&`/`||`, local variables, method calls, blocks
//! (`do ... end` / `{ ... }` with positional params, closing over
//! enclosing locals), `yield` and `block_given?`, `if`/`unless`/`while`
//! control flow, `def`s with every parameter kind (see `compileDef`) and
//! `return`, `class`/`module` definitions (with a superclass, `include`,
//! instance and `def self.` methods), ivar reads and writes, global reads
//! and writes, `self`, constants (`MAX = 10`, `MAX`, `Foo::Bar`), class
//! variables (`@@count`), `raise`,
//! `begin`/`rescue`/`else`/`ensure`/`retry`, `case`/`when`, `case`/`in`
//! pattern matching (`compileCaseMatch`), `for`,
//! `break`/`next`/`redo` in loops, `next` in a block, multiple assignment
//! (`compileDestructure`), compound assignment (`compileOpAssign`) and
//! `super` (`compileSuper`).
//! Everything else (`break`/`redo`/`return` in a block,
//! `when *list`, etc.) compiles to `error.UnsupportedNode`.
//!
//! A value a construct keeps across its parts (a `case` subject, a `for`
//! loop's list and position, a compound assignment's receiver, a loop's
//! stack mark) lives in a hidden local, named by `hiddenName` and reserved
//! like any other (see `countNewLocals`).
//!
//! A class or module body compiles like a `def` body: a zero-argument
//! function guarded by a `jump`, run by `exec_class_body` with the class as
//! `self`. A `def` inside it lowers to `define_method`, so methods are
//! installed when the body runs, as in Ruby.
//!
//! Every scope (the program, a `def` or class body, a block) reserves a
//! stack slot for each local it declares as soon as it starts, with one
//! `push_nil` per local after its parameters (see `reserveLocals`). Locals
//! therefore sit at fixed slots below every temporary, which is what lets
//! `raise` cut the stack back to a handler's depth without losing them.
//!
//! A block is compiled inline behind a `jump`, like a `def` body, and ends
//! in `return_block`. It has its own locals table; a name it can't find
//! there resolves to an enclosing scope's local (`push_upvalue` /
//! `set_upvalue`, `depth` scopes out). A `def` or class body starts a fresh
//! chain: it can't see the locals around it, as in Ruby.
//!
//! `begin`/`rescue` lowers to one catch-all handler whose body tests each
//! clause's classes in order (`match_exception`) and re-raises if none
//! match; `ensure` adds an outer catch-all handler that runs the ensure
//! code and re-raises, with a copy of that code on the normal path; `retry`
//! jumps back to the `rescue` handler's `push_handler`. See `compileBegin`.
//!
//! A method's parameters take its first local slots, in declaration order
//! (requireds, optionals, `*rest`, posts, keywords, `**kwrest`, `&block`);
//! the VM binds a call's arguments into them (see `vm/args.zig`). The body
//! opens with a prologue that evaluates each default the call didn't
//! supply (see `compileFunctionBody`). `return` pops the handlers of the
//! `begin` blocks it leaves and runs their `ensure` code on the way out
//! (see `compileReturn`).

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
    /// An AST node kind this compiler does not yet lower (e.g. a `&blk`
    /// block argument, `break` in a block, `super` outside a method), or
    /// `retry` outside a `rescue` clause.
    UnsupportedNode,
    /// The constant pool (or method-name pool, which shares it) exceeded
    /// `u32` addressable slots (`ConstantPool.max_constants`).
    TooManyConstants,
    /// The locals table exceeded `u16` addressable slots.
    TooManyLocals,
    /// A jump target did not fit in a `u32` offset (a 4 GB program).
    JumpTooFar,
    /// A local variable was read before ever being declared in this scope.
    UndefinedVariable,
};

/// Compiled bytecode: a flat instruction stream plus the constant pool
/// `push_const`/`call_method` index into, and the source line each
/// instruction came from (see `lineAt`).
pub const Chunk = struct {
    code: std.ArrayListUnmanaged(u8) = .empty,
    constants: ConstantPool = .{},
    /// The source line table: one entry per run of consecutive code bytes
    /// compiled from the same line, in code order. An entry covers the
    /// bytes from its `offset` up to the next entry's. Empty for code
    /// compiled from an AST without source locations.
    lines: std.ArrayListUnmanaged(LineStart) = .empty,
    /// The source file the chunk was compiled from, as errors and
    /// backtraces name it. Borrowed: it must outlive the chunk.
    file: []const u8 = "(eval)",
    /// Code appended after the main program from other files (`require`d
    /// ones), in code order: each entry names the file the code from its
    /// `offset` on, up to the next entry's, was compiled from. Code before
    /// the first entry is `file`'s.
    files: std.ArrayListUnmanaged(FileStart) = .empty,

    /// Where the code of another file starts (see `Chunk.files`).
    pub const FileStart = struct {
        offset: u32,
        /// Borrowed: it must outlive the chunk.
        name: []const u8,
    };

    /// Where a run of same-line code starts (see `Chunk.lines`).
    pub const LineStart = struct {
        offset: u32,
        /// 1-based.
        line: u32,
    };

    pub fn deinit(self: *Chunk, allocator: std.mem.Allocator) void {
        self.code.deinit(allocator);
        self.constants.deinit(allocator);
        self.lines.deinit(allocator);
        self.files.deinit(allocator);
    }

    /// The source file the code at offset `offset` was compiled from.
    pub fn fileAt(self: *const Chunk, offset: usize) []const u8 {
        const items = self.files.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (items[mid].offset <= offset) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) self.file else items[lo - 1].name;
    }

    /// Record that the code from `offset` on comes from `line`, unless the
    /// run before it already does. `offset` must not precede the last
    /// entry's.
    pub fn markLine(self: *Chunk, allocator: std.mem.Allocator, offset: usize, line: u32) error{OutOfMemory}!void {
        const items = self.lines.items;
        if (items.len > 0) {
            const last = &items[items.len - 1];
            if (last.line == line) return;
            // Nothing was emitted for the previous line: replace its entry.
            if (last.offset == offset) {
                last.line = line;
                // ... which may merge with the run before it.
                if (items.len > 1 and items[items.len - 2].line == line) _ = self.lines.pop();
                return;
            }
        }
        try self.lines.append(allocator, .{ .offset = @intCast(offset), .line = line });
    }

    /// The source line of the instruction (or operand byte) at code
    /// offset `offset`, or 0 if the chunk has no line for it.
    pub fn lineAt(self: *const Chunk, offset: usize) u32 {
        const items = self.lines.items;
        // The last entry starting at or before `offset`.
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (items[mid].offset <= offset) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) 0 else items[lo - 1].line;
    }
};

/// Lowers a Fola AST into a `Chunk`. Everything, `def` bodies included, goes
/// into one shared chunk; a `def` body gets its own fresh locals table while
/// it compiles (see `compileDef`).
pub const Compiler = struct {
    allocator: std.mem.Allocator,
    chunk: Chunk = .{},
    locals: std.ArrayListUnmanaged([]const u8) = .empty,
    /// True while compiling a `def` body. A `def`, `class` or `module`
    /// nested inside one is rejected.
    in_def: bool = false,
    /// True while compiling anything lexically inside a `class`/`module`
    /// body, including its methods.
    in_class_body: bool = false,
    /// Locals tables of the scopes lexically enclosing the block being
    /// compiled, outermost first (empty outside a block). A name missing
    /// from `locals` is looked up here, innermost first, and compiles to an
    /// upvalue access.
    outer_scopes: std.ArrayListUnmanaged(std.ArrayListUnmanaged([]const u8)) = .empty,
    /// How many local slots the current scope reserved (see
    /// `reserveLocals`). `declareLocal` never hands out a slot past it.
    reserved_locals: usize = 0,
    /// While compiling a `rescue` clause body: the bytecode offset of its
    /// `push_handler`, where `retry` jumps. `null` anywhere `retry` isn't
    /// allowed.
    retry_target: ?usize = null,
    /// The exception handlers the code being compiled runs under, within
    /// the current `def` body, outermost first: a `rescue` handler while
    /// compiling its protected body, an `ensure` handler (with its code)
    /// until the `ensure` code runs. `return` unwinds through them.
    handler_scopes: std.ArrayListUnmanaged(HandlerScope) = .empty,
    /// The `while`/`until`/`for` loops enclosing the code being compiled,
    /// within the current `def` or block body, outermost first. `break`,
    /// `next` and `redo` jump out of or within the innermost.
    loops: std.ArrayListUnmanaged(LoopScope) = .empty,
    /// While compiling a block body: how many `handler_scopes` were open
    /// where the block starts, which a `next` in it leaves open. `null`
    /// outside a block.
    block_handler_base: ?usize = null,
    /// Set by a call right before it compiles its block, when it has
    /// registered the handler a `break` in that block ends at (see
    /// `compileCall`); the block takes it as `break_ok`.
    pending_break: bool = false,
    /// Whether a `break` in the block being compiled has that handler.
    break_ok: bool = false,
    /// Whether the `def` being compiled registered the handler a `return`
    /// in one of its blocks returns to (see `compileFunctionBody`).
    return_ok: bool = false,
    /// Names of the hidden locals (see `hiddenName`) and of the setters
    /// compound assignments call, alive as long as the compiler.
    names: std.heap.ArenaAllocator,
    /// The source line of the node being compiled, which every byte
    /// emitted is recorded under (see `Chunk.lines`). 0 until a node with
    /// a location is reached.
    line: u32 = 0,

    const HandlerScope = union(enum) {
        rescue,
        ensure: ast.Node,
    };

    /// A loop `break`/`next`/`redo` can reach. Each loop stores the
    /// operand stack height in a hidden local on entry (`mark_stack`), so
    /// a jump from the middle of an expression drops that expression's
    /// temporaries first (`reset_stack`).
    const LoopScope = struct {
        mark_slot: u16,
        /// `handler_scopes.len` at the loop: a jump out of the body leaves
        /// the handlers past it.
        handler_depth: usize,
        /// Where `redo` jumps: the body's start.
        redo_target: usize,
        /// Where `next` jumps, if already known (a `while`'s condition);
        /// else (a `for`'s step) the `next`s are patched in `next_jumps`.
        next_target: ?usize,
        next_jumps: std.ArrayListUnmanaged(usize) = .empty,
        /// `break`s, which jump with their value on the stack to just
        /// past the loop's own end value.
        break_jumps: std.ArrayListUnmanaged(usize) = .empty,

        fn deinit(loop: *LoopScope, allocator: std.mem.Allocator) void {
            loop.next_jumps.deinit(allocator);
            loop.break_jumps.deinit(allocator);
        }
    };

    pub fn init(allocator: std.mem.Allocator) Compiler {
        return .{ .allocator = allocator, .names = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Compiler) void {
        self.names.deinit();
        for (self.loops.items) |*loop| loop.deinit(self.allocator);
        self.loops.deinit(self.allocator);
        self.chunk.deinit(self.allocator);
        self.locals.deinit(self.allocator);
        for (self.outer_scopes.items) |*scope| scope.deinit(self.allocator);
        self.outer_scopes.deinit(self.allocator);
        self.handler_scopes.deinit(self.allocator);
    }

    //--------------------------------------------------------------------
    // Emission helpers
    //--------------------------------------------------------------------

    fn emitByte(self: *Compiler, byte: u8) CompileError!void {
        if (self.line != 0) try self.chunk.markLine(self.allocator, self.chunk.code.items.len, self.line);
        try self.chunk.code.append(self.allocator, byte);
    }

    fn emitOp(self: *Compiler, op: OpCode) CompileError!void {
        try self.emitByte(@intFromEnum(op));
    }

    fn emitU16(self: *Compiler, v: u16) CompileError!void {
        try self.emitByte(@intCast((v >> 8) & 0xff));
        try self.emitByte(@intCast(v & 0xff));
    }

    /// Emits a constant-pool index operand (a `u32`).
    fn emitPool(self: *Compiler, idx: constant_pool.Index) CompileError!void {
        try self.emitU32(idx);
    }

    fn emitU32(self: *Compiler, v: u32) CompileError!void {
        try self.emitU16(@intCast(v >> 16));
        try self.emitU16(@intCast(v & 0xffff));
    }

    /// Emits an absolute jump/handler target operand (a `u32`).
    fn emitTarget(self: *Compiler, target: usize) CompileError!void {
        if (target > std.math.maxInt(u32)) return error.JumpTooFar;
        try self.emitU32(@intCast(target));
    }

    /// Adds `v` to the constant pool, returning its index. Strings and
    /// symbols (which cover method names) are interned by `ConstantPool`.
    fn addConstant(self: *Compiler, v: Value) CompileError!constant_pool.Index {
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
        try self.emitPool(idx);
    }

    /// Emits `op` followed by a four-byte placeholder operand, returning the
    /// placeholder's byte offset so it can be backpatched via `patchJump`.
    fn emitJump(self: *Compiler, op: OpCode) CompileError!usize {
        try self.emitOp(op);
        const offset = self.chunk.code.items.len;
        try self.emitU32(0); // placeholder, backpatched by patchJump
        return offset;
    }

    /// Backpatches the four-byte placeholder at `offset` (as written by
    /// `emitJump`) to the current end of the code buffer.
    fn patchJump(self: *Compiler, offset: usize) CompileError!void {
        const target = self.chunk.code.items.len;
        if (target > std.math.maxInt(u32)) return error.JumpTooFar;
        std.mem.writeInt(u32, self.chunk.code.items[offset..][0..4], @intCast(target), .big);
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
    /// first assignment seen in this scope. The slot was reserved when the
    /// scope started (see `reserveLocals`).
    fn declareLocal(self: *Compiler, name: []const u8) CompileError!u16 {
        if (self.resolveLocal(name)) |slot| return slot;
        if (self.locals.items.len > std.math.maxInt(u16)) return error.TooManyLocals;
        // `countNewLocals` missed a node kind that declares locals: there's
        // no reserved slot to give out.
        if (self.locals.items.len >= self.reserved_locals) return error.UnsupportedNode;
        const slot: u16 = @intCast(self.locals.items.len);
        try self.locals.append(self.allocator, name);
        return slot;
    }

    /// Where a variable name resolves: `depth` 0 is a local of the current
    /// scope, `depth` n a local of the scope n blocks out.
    const VarRef = struct { depth: u8, slot: u16 };

    fn resolveVar(self: *Compiler, name: []const u8) CompileError!?VarRef {
        if (self.resolveLocal(name)) |slot| return .{ .depth = 0, .slot = slot };
        var i = self.outer_scopes.items.len;
        while (i > 0) {
            i -= 1;
            for (self.outer_scopes.items[i].items, 0..) |local, slot| {
                if (!std.mem.eql(u8, local, name)) continue;
                const depth = self.outer_scopes.items.len - i;
                if (depth > std.math.maxInt(u8)) return error.UnsupportedNode;
                return .{ .depth = @intCast(depth), .slot = @intCast(slot) };
            }
        }
        return null;
    }

    /// Pops the top of the stack into the variable `ref` names.
    fn emitStore(self: *Compiler, ref: VarRef) CompileError!void {
        if (ref.depth == 0) {
            try self.emitOp(.set_local);
        } else {
            try self.emitOp(.set_upvalue);
            try self.emitByte(ref.depth);
        }
        try self.emitU16(ref.slot);
    }

    /// Reserves a slot for every local `body` will declare in the current
    /// scope, after any already declared (its parameters): one `push_nil`
    /// each, so the scope's locals occupy `bp + 0 ..` before any temporary
    /// is pushed.
    fn reserveLocals(self: *Compiler, body: ast.Node) CompileError!void {
        try self.reserveLocalsIn(&.{body});
    }

    /// `reserveLocals` for several nodes compiled in the same scope (a
    /// method's parameter defaults and its body).
    fn reserveLocalsIn(self: *Compiler, nodes: []const ast.Node) CompileError!void {
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(self.allocator);
        for (nodes) |node| try self.countNewLocals(node, &names);
        self.reserved_locals = self.locals.items.len + names.count();
        for (0..names.count()) |_| try self.emitOp(.push_nil);
    }

    /// Adds to `names` every variable `node` assigns (or binds with
    /// `rescue => name`) that isn't already visible from the current scope.
    /// Doesn't descend into `def`, class or block bodies, which have their
    /// own scopes. Must cover every node `compileNode` accepts that can
    /// contain a local assignment.
    fn countNewLocals(self: *Compiler, node: ast.Node, names: *std.StringHashMapUnmanaged(void)) CompileError!void {
        switch (node) {
            .program => |n| for (n.statements) |s| try self.countNewLocals(s, names),
            .statements => |n| for (n.statements) |s| try self.countNewLocals(s, names),
            .binary => |n| {
                try self.countNewLocals(n.left, names);
                try self.countNewLocals(n.right, names);
            },
            .unary => |n| try self.countNewLocals(n.operand, names),
            .array_literal => |n| for (n.elements) |e| try self.countNewLocals(e, names),
            .splat => |n| try self.countNewLocals(n.value, names),
            .range => |n| {
                try self.countNewLocals(n.start, names);
                try self.countNewLocals(n.end, names);
            },
            .index => |n| {
                try self.countNewLocals(n.object, names);
                try self.countNewLocals(n.index, names);
            },
            .hash_literal => |n| for (n.elements) |pair| {
                try self.countNewLocals(pair.key, names);
                try self.countNewLocals(pair.value, names);
            },
            .return_node => |n| if (n.value) |v| try self.countNewLocals(v, names),
            .local_variable_write => |n| {
                try self.countName(n.name, names);
                try self.countNewLocals(n.value, names);
            },
            .instance_variable_write => |n| try self.countNewLocals(n.value, names),
            .global_variable_write => |n| try self.countNewLocals(n.value, names),
            .constant_write => |n| try self.countNewLocals(n.value, names),
            .class_variable_write => |n| try self.countNewLocals(n.value, names),
            .call => |n| {
                if (n.receiver) |r| try self.countNewLocals(r, names);
                for (n.args) |a| try self.countNewLocals(a, names);
            },
            .yield_node => |n| for (n.args) |a| try self.countNewLocals(a, names),
            .super_node => |n| for (n.args) |a| try self.countNewLocals(a, names),
            .if_node => |n| {
                try self.countNewLocals(n.condition, names);
                try self.countNewLocals(n.then_branch, names);
                for (n.elsif_branches) |b| {
                    try self.countNewLocals(b.condition, names);
                    try self.countNewLocals(b.body, names);
                }
                if (n.else_branch) |e| try self.countNewLocals(e, names);
            },
            .unless_node => |n| {
                try self.countNewLocals(n.condition, names);
                try self.countNewLocals(n.then_branch, names);
                if (n.else_branch) |e| try self.countNewLocals(e, names);
            },
            .while_node => |n| {
                try self.countNewLocals(n.condition, names);
                try self.countNewLocals(n.body, names);
                try names.put(self.allocator, try self.hiddenName(n, "loop"), {});
            },
            .and_node => |n| {
                try self.countNewLocals(n.left, names);
                try self.countNewLocals(n.right, names);
            },
            .or_node => |n| {
                try self.countNewLocals(n.left, names);
                try self.countNewLocals(n.right, names);
            },
            .break_node => |n| if (n.value) |v| try self.countNewLocals(v, names),
            .next_node => |n| if (n.value) |v| try self.countNewLocals(v, names),
            .for_node => |n| {
                for (n.vars) |v| try self.countName(v.name, names);
                try self.countNewLocals(n.iterable, names);
                try self.countNewLocals(n.body, names);
                for ([_][]const u8{ "loop", "for-value", "for-list", "for-index" }) |tag| {
                    try names.put(self.allocator, try self.hiddenName(n, tag), {});
                }
            },
            .case_node => |n| {
                if (n.expression) |e| {
                    try self.countNewLocals(e, names);
                    try names.put(self.allocator, try self.hiddenName(n, "case"), {});
                }
                for (n.whens) |when| {
                    for (when.conditions) |c| try self.countNewLocals(c, names);
                    try self.countNewLocals(when.body, names);
                }
                if (n.else_branch) |e| try self.countNewLocals(e, names);
            },
            .case_match_node => |n| {
                try self.countNewLocals(n.expression, names);
                try names.put(self.allocator, try self.hiddenName(n, "case"), {});
                try names.put(self.allocator, try self.hiddenName(n, "case-mark"), {});
                for (n.clauses) |*clause| {
                    try self.countPattern(&clause.pattern, names);
                    if (clause.guard) |g| try self.countNewLocals(g, names);
                    try self.countNewLocals(clause.body, names);
                }
                if (n.else_branch) |e| try self.countNewLocals(e, names);
            },
            .multi_write => |n| {
                for (n.lefts) |t| try self.countTarget(t, names);
                if (n.rest) |t| try self.countTarget(t, names);
                for (n.rights) |t| try self.countTarget(t, names);
                if (n.value) |v| try self.countNewLocals(v, names);
            },
            .op_assign => |n| {
                try self.countTarget(n.target, names);
                try self.countNewLocals(n.value, names);
                if (n.target == .call) {
                    try names.put(self.allocator, try self.hiddenName(n, "recv"), {});
                    try names.put(self.allocator, try self.hiddenName(n, "new"), {});
                    if (n.target.call.args.len > op_assign_arg_tags.len) return error.UnsupportedNode;
                    for (op_assign_arg_tags[0..n.target.call.args.len]) |tag| {
                        try names.put(self.allocator, try self.hiddenName(n, tag), {});
                    }
                }
            },
            .begin => |n| {
                try self.countNewLocals(n.body, names);
                for (n.rescues) |clause| {
                    for (clause.exceptions) |e| try self.countNewLocals(e, names);
                    if (clause.variable) |v| try self.countName(v.name, names);
                    try self.countNewLocals(clause.body, names);
                }
                if (n.else_branch) |e| try self.countNewLocals(e, names);
                if (n.ensure_branch) |e| try self.countNewLocals(e.body, names);
            },
            else => {},
        }
    }

    /// `countNewLocals` for a pattern: the variables it binds, the
    /// expressions in it, and the hidden locals `compilePattern` keeps its
    /// state in.
    fn countPattern(self: *Compiler, pattern: *const ast.Pattern, names: *std.StringHashMapUnmanaged(void)) CompileError!void {
        switch (pattern.*) {
            .value => |expr| try self.countNewLocals(expr, names),
            .binding => |name| try self.countName(name, names),
            .wildcard, .unsupported => {},
            .capture => |c| {
                try self.countPattern(c.pattern, names);
                try self.countName(c.name, names);
            },
            .array => |*p| {
                if (p.constant) |c| try self.countNewLocals(c, names);
                for (p.requireds) |*e| try self.countPattern(e, names);
                for (p.posts) |*e| try self.countPattern(e, names);
                if (p.rest) |name| try self.countName(name, names);
            },
            .hash => |*p| {
                if (p.constant) |c| try self.countNewLocals(c, names);
                for (p.entries) |*entry| {
                    try self.countNewLocals(entry.key, names);
                    try self.countPattern(&entry.pattern, names);
                }
                if (p.rest == .binding) try self.countName(p.rest.binding, names);
            },
            .find => |*p| {
                if (p.constant) |c| try self.countNewLocals(c, names);
                for (p.requireds) |*e| try self.countPattern(e, names);
                if (p.left) |name| try self.countName(name, names);
                if (p.right) |name| try self.countName(name, names);
                for ([_][]const u8{ "find-list", "find-index", "find-mark" }) |tag| {
                    try names.put(self.allocator, try self.hiddenName(pattern, tag), {});
                }
            },
            .alternative => |alt| {
                try names.put(self.allocator, try self.hiddenName(pattern, "alt-mark"), {});
                try self.countPattern(alt.left, names);
                try self.countPattern(alt.right, names);
            },
        }
    }

    fn countName(self: *Compiler, name: []const u8, names: *std.StringHashMapUnmanaged(void)) CompileError!void {
        if (try self.resolveVar(name) != null) return;
        try names.put(self.allocator, name, {});
    }

    /// The name of a hidden local `node` keeps a value in (`tag` says
    /// which): a `case` subject, a loop's stack mark, a `for` loop's
    /// position, a compound assignment's receiver. `<` keeps it apart from
    /// every variable name.
    fn hiddenName(self: *Compiler, node: anytype, tag: []const u8) CompileError![]const u8 {
        return std.fmt.allocPrint(self.names.allocator(), "<{s}:{x}>", .{ tag, @intFromPtr(node) });
    }

    /// The slot of a hidden local, which `countNewLocals` reserved.
    fn hiddenSlot(self: *Compiler, node: anytype, tag: []const u8) CompileError!u16 {
        return self.declareLocal(try self.hiddenName(node, tag));
    }

    /// The hidden locals a compound assignment to `target` needs: its
    /// receiver's, each argument's and the new value's.
    const op_assign_arg_tags = [_][]const u8{ "arg0", "arg1", "arg2", "arg3", "arg4", "arg5", "arg6", "arg7" };

    fn countTarget(self: *Compiler, target: ast.Node, names: *std.StringHashMapUnmanaged(void)) CompileError!void {
        switch (target) {
            .local_variable_read => |t| try self.countName(t.name, names),
            .call => |t| {
                if (t.receiver) |r| try self.countNewLocals(r, names);
                for (t.args) |a| try self.countNewLocals(a, names);
            },
            .multi_write => try self.countNewLocals(target, names),
            else => {},
        }
    }

    //--------------------------------------------------------------------
    // Compilation entry points
    //--------------------------------------------------------------------

    fn compileLoaded(self: *Compiler, node: ast.Node, file: []const u8, start: usize) CompileError!void {
        try self.chunk.files.append(self.allocator, .{ .offset = @intCast(start), .name = file });
        try self.compileProgram(node);
        try self.emitOp(.return_op);
    }

    /// Compile `node`, a file loaded by `require`/`load`, onto the end of
    /// `chunk` (whose buffers must come from `allocator`) and close it off
    /// with a `return_op`, so running it from the returned offset ends
    /// there with its value. The file has top-level locals of its own,
    /// and its code is recorded as `file`'s (see `Chunk.files`).
    ///
    /// Everything already in `chunk`, constants and code offsets included,
    /// stays as it is, so what the VM cached about it remains valid. A
    /// compile error leaves `chunk`'s code as it was. The arena holding the
    /// names the code refers to is appended to `names`, to be freed once
    /// `chunk` is no longer used.
    pub fn compileOnto(
        allocator: std.mem.Allocator,
        chunk: *Chunk,
        node: ast.Node,
        file: []const u8,
        names: *std.ArrayListUnmanaged(std.heap.ArenaAllocator),
    ) CompileError!usize {
        var c = Compiler.init(allocator);
        // `chunk` belongs to the caller, not to this compiler.
        defer {
            c.chunk = .{};
            c.deinit();
        }
        c.chunk = chunk.*;
        const start = c.chunk.code.items.len;
        const lines_len = c.chunk.lines.items.len;
        const files_len = c.chunk.files.items.len;
        const compiled = c.compileLoaded(node, file, start);
        if (compiled) {
            names.append(allocator, c.names) catch return error.OutOfMemory;
            c.names = std.heap.ArenaAllocator.init(allocator);
        } else |_| {
            c.chunk.code.shrinkRetainingCapacity(start);
            c.chunk.lines.shrinkRetainingCapacity(lines_len);
            c.chunk.files.shrinkRetainingCapacity(files_len);
        }
        chunk.* = c.chunk;
        try compiled;
        return start;
    }

    /// Compile `node`, one input of a session (a REPL line), onto the end
    /// of `chunk`, as `compileOnto` does a loaded file, with two
    /// differences: the code isn't closed off with a `return_op`, so the
    /// top-level frame the session keeps survives it (running it to the
    /// end of the chunk leaves its value on the stack), and `locals` holds
    /// the names of that frame's variables, which the code reads and
    /// writes, adding the ones it introduces. A compile error leaves both
    /// `chunk` and `locals` as they were.
    pub fn compileInput(
        allocator: std.mem.Allocator,
        chunk: *Chunk,
        node: ast.Node,
        file: []const u8,
        names: *std.ArrayListUnmanaged(std.heap.ArenaAllocator),
        locals: *std.ArrayListUnmanaged([]const u8),
    ) CompileError!usize {
        var c = Compiler.init(allocator);
        // `chunk` and `locals` belong to the caller, not to this compiler.
        defer {
            c.chunk = .{};
            c.locals = .empty;
            c.deinit();
        }
        c.chunk = chunk.*;
        c.locals = locals.*;
        const start = c.chunk.code.items.len;
        const lines_len = c.chunk.lines.items.len;
        const files_len = c.chunk.files.items.len;
        const locals_len = c.locals.items.len;
        const compiled = c.compileSessionInput(node, file, start);
        if (compiled) {
            names.append(allocator, c.names) catch return error.OutOfMemory;
            c.names = std.heap.ArenaAllocator.init(allocator);
        } else |_| {
            c.chunk.code.shrinkRetainingCapacity(start);
            c.chunk.lines.shrinkRetainingCapacity(lines_len);
            c.chunk.files.shrinkRetainingCapacity(files_len);
            c.locals.shrinkRetainingCapacity(locals_len);
        }
        chunk.* = c.chunk;
        locals.* = c.locals;
        try compiled;
        return start;
    }

    fn compileSessionInput(self: *Compiler, node: ast.Node, file: []const u8, start: usize) CompileError!void {
        try self.chunk.files.append(self.allocator, .{ .offset = @intCast(start), .name = file });
        try self.compileProgram(node);
    }

    /// Compiles a whole program (or any statement-list node) into `self.chunk`.
    pub fn compileProgram(self: *Compiler, node: ast.Node) CompileError!void {
        self.line = nodeLine(node);
        try self.reserveLocals(node);
        switch (node) {
            .program => |n| try self.compileStatements(n.statements),
            .statements => |n| try self.compileStatements(n.statements),
            else => try self.compileStatements(&[_]ast.Node{node}),
        }
    }

    /// Compiles a statement list, discarding the value of every statement
    /// but the last (`pop` after each non-final statement) so only the
    /// block's final expression value remains on the stack.
    fn compileStatements(self: *Compiler, statements: []const ast.Node) CompileError!void {
        if (statements.len == 0) {
            try self.emitOp(.push_nil);
            return;
        }
        for (statements, 0..) |stmt, i| {
            try self.compileNode(stmt);
            // Whatever follows a `return` can never run: drop it. The
            // `return` stands in for the list's value, as it would
            // as the last statement.
            if (stmt == .return_node) break;
            if (i != statements.len - 1) try self.emitOp(.pop);
        }
    }

    fn compileNode(self: *Compiler, node: ast.Node) CompileError!void {
        // The node's code is recorded under its line; the parent's code
        // after it, under the parent's again.
        const saved_line = self.line;
        defer self.line = saved_line;
        const line = nodeLine(node);
        if (line != 0) self.line = line;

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
            .array_literal => |n| try self.compileArrayLiteral(n.elements),
            .hash_literal => |n| {
                if (n.elements.len > std.math.maxInt(u16)) return error.UnsupportedNode;
                for (n.elements) |pair| {
                    try self.compileNode(pair.key);
                    try self.compileNode(pair.value);
                }
                try self.emitOp(.build_hash);
                try self.emitU16(@intCast(n.elements.len));
            },

            .range => |n| {
                try self.compileNode(n.start);
                try self.compileNode(n.end);
                try self.emitOp(.build_range);
                try self.emitByte(@intFromBool(!n.inclusive));
            },
            // `x[i]` is a call of `[]`, as the translator produces it.
            .index => |n| {
                try self.compileNode(n.object);
                try self.compileNode(n.index);
                try self.emitOp(.call_method);
                try self.emitPool(try self.addConstant(.{ .symbol = "[]" }));
                try self.emitByte(1);
            },

            .binary => |n| try self.compileBinary(n),
            .unary => |n| try self.compileUnary(n),

            .local_variable_read => |n| try self.compileLocalRead(n),
            .local_variable_write => |n| try self.compileLocalWrite(n),
            .instance_variable_read => |n| try self.emitNamed(.get_ivar, n.name),
            .instance_variable_write => |n| {
                try self.compileNode(n.value);
                // Like a local write: the assigned value is the expression's value.
                try self.emitOp(.dup);
                try self.emitNamed(.set_ivar, n.name);
            },
            .global_variable_read => |n| try self.emitNamed(.push_global, n.name),
            .global_variable_write => |n| {
                try self.compileNode(n.value);
                try self.emitOp(.dup);
                try self.emitNamed(.set_global, n.name);
            },
            .self => try self.emitOp(.push_self),
            .constant_read => |n| try self.emitNamed(.push_constant, n.name),
            .constant_write => |n| {
                try self.compileNode(n.value);
                try self.emitOp(.dup);
                try self.emitNamed(.set_constant, n.name);
            },
            .class_variable_read => |n| try self.emitNamed(.push_class_var, n.name),
            .class_variable_write => |n| {
                try self.compileNode(n.value);
                try self.emitOp(.dup);
                try self.emitNamed(.set_class_var, n.name);
            },

            .call => |n| try self.compileCall(n),
            .def => |n| try self.compileDef(n),
            .class_def => |n| try self.compileClassBody(n.name, n.superclass, n.body, false),
            .module_def => |n| try self.compileClassBody(n.name, null, n.body, true),
            .no_op => try self.emitOp(.push_nil),

            .if_node => |n| try self.compileIf(n),
            .unless_node => |n| try self.compileUnless(n),
            .while_node => |n| try self.compileWhile(n),
            .for_node => |n| try self.compileFor(n),
            .case_node => |n| try self.compileCase(n),
            .case_match_node => |n| try self.compileCaseMatch(n),
            .and_node => |n| try self.compileShortCircuit(n.left, n.right, .jump_if_false),
            .or_node => |n| try self.compileShortCircuit(n.left, n.right, .jump_if_true),
            .break_node => |n| try self.compileBreak(n),
            .next_node => |n| try self.compileNext(n),
            .redo_node => try self.compileRedo(),
            .multi_write => |n| {
                try self.compileNode(n.value orelse return error.UnsupportedNode);
                try self.emitOp(.dup); // the expression's value
                try self.compileDestructure(n);
            },
            .op_assign => |n| try self.compileOpAssign(n),

            .super_node => |n| try self.compileSuper(n),
            .yield_node => |n| {
                if (n.args.len > std.math.maxInt(u8)) return error.UnsupportedNode;
                for (n.args) |arg| try self.compileNode(arg);
                try self.emitOp(.yield_op);
                try self.emitByte(@intCast(n.args.len));
            },
            .begin => |n| try self.compileBegin(n),
            .return_node => |n| try self.compileReturn(n),
            .retry => {
                const target = self.retry_target orelse return error.UnsupportedNode;
                try self.emitOp(.jump);
                try self.emitTarget(target);
            },

            else => return error.UnsupportedNode,
        }
    }

    /// The (1-based) source line `node` starts on, or 0 if it has no
    /// location (an AST built without source, as in unit tests).
    fn nodeLine(node: ast.Node) u32 {
        return switch (node) {
            inline else => |n| if (@hasField(@TypeOf(n.*), "loc")) n.loc.line else 0,
        };
    }

    /// Emits `op` with a `.symbol` constant operand naming an ivar, global or constant.
    fn emitNamed(self: *Compiler, op: OpCode, name: []const u8) CompileError!void {
        const idx = try self.addConstant(.{ .symbol = name });
        try self.emitOp(op);
        try self.emitPool(idx);
    }

    /// Compiles `body` as a zero-argument function placed inline behind a
    /// `jump` (the layout `compileDef` uses), with its own fresh locals
    /// table. Leaves the function's constant index in the return value;
    /// the caller emits whatever instruction installs or runs it.
    fn compileFunctionBody(
        self: *Compiler,
        name: []const u8,
        params: []const ast.ParameterNode,
        body: ast.Node,
        is_def: bool,
    ) CompileError!constant_pool.Index {
        const skip_jump = try self.emitJump(.jump);
        const start_ip = self.chunk.code.items.len;

        const func_idx = try self.chunk.constants.addFunction(self.allocator, .{
            .name = name,
            .params = params,
            .body = undefined, // interpreted only by the tree-walker; the VM jumps to bytecode_start
            .bytecode_start = start_ip,
        });

        // A `def` or class body can't see the locals around it, so it
        // starts a fresh scope chain rather than nesting in `outer_scopes`.
        const saved_locals = self.locals;
        const saved_outer = self.outer_scopes;
        const saved_reserved = self.reserved_locals;
        const saved_retry = self.retry_target;
        const saved_in_def = self.in_def;
        const saved_handlers = self.handler_scopes;
        const saved_loops = self.loops;
        const saved_block_base = self.block_handler_base;
        const saved_return_ok = self.return_ok;
        self.return_ok = false;
        self.locals = .empty;
        self.outer_scopes = .empty;
        self.retry_target = null;
        self.in_def = is_def;
        self.handler_scopes = .empty;
        self.loops = .empty;
        self.block_handler_base = null;
        defer {
            self.locals.deinit(self.allocator);
            self.outer_scopes.deinit(self.allocator);
            self.handler_scopes.deinit(self.allocator);
            self.loops.deinit(self.allocator); // empty: each loop pops itself
            self.locals = saved_locals;
            self.outer_scopes = saved_outer;
            self.reserved_locals = saved_reserved;
            self.retry_target = saved_retry;
            self.in_def = saved_in_def;
            self.handler_scopes = saved_handlers;
            self.loops = saved_loops;
            self.block_handler_base = saved_block_base;
            self.return_ok = saved_return_ok;
        }
        self.reserved_locals = params.len;
        for (params) |p| _ = try self.declareLocal(paramSlotName(p));

        var defaults: std.ArrayListUnmanaged(ast.Node) = .empty;
        defer defaults.deinit(self.allocator);
        for (params) |p| if (p.default_value) |d| try defaults.append(self.allocator, d);
        try defaults.append(self.allocator, body);
        try self.reserveLocalsIn(defaults.items);

        // Prologue: evaluate each default the call didn't supply, left to
        // right, so a default can use the parameters before it.
        for (params, 0..) |p, i| {
            const default = p.default_value orelse continue;
            try self.emitOp(.jump_if_arg_given);
            try self.emitByte(@intCast(i)); // `compileDef` checked it fits
            const skip = self.chunk.code.items.len;
            try self.emitU32(0);
            try self.compileNode(default);
            try self.emitOp(.set_local);
            try self.emitU16(@intCast(i));
            try self.patchJump(skip);
        }

        // A `return` in a block returns from this method: it is caught by a
        // handler registered before anything else of the body runs.
        //
        // ```
        //     push_handler RETURN_CLASS, handler
        //     <body>
        //     pop_handler; return_op
        // handler:                       ; the ReturnSignal is on the stack
        //     break_value; return_op
        // ```
        const return_handler: ?usize = if (is_def and hasJump(.ret, body, false)) blk: {
            try self.emitOp(.push_handler);
            try self.emitPool(instructions.RETURN_CLASS);
            const offset = self.chunk.code.items.len;
            try self.emitU32(0);
            try self.handler_scopes.append(self.allocator, .rescue);
            self.return_ok = true;
            break :blk offset;
        } else null;

        try self.compileNode(body);
        if (return_handler) |handler| {
            _ = self.handler_scopes.pop();
            try self.emitOp(.pop_handler);
            try self.emitOp(.return_op);
            try self.patchJump(handler);
            try self.emitOp(.break_value);
        }
        try self.emitOp(.return_op);

        try self.patchJump(skip_jump);
        return func_idx;
    }

    /// The local a parameter binds. An anonymous `*`, `**` or `&` still
    /// takes a slot, under a name no variable can have.
    fn paramSlotName(p: ast.ParameterNode) []const u8 {
        if (p.name.len > 0) return p.name;
        return switch (p.kind) {
            .rest => "*",
            .keyword_rest => "**",
            .block => "&",
            else => p.name,
        };
    }

    /// Compiles `class Name [< Super] ... end` or `module Name ... end`:
    /// evaluates the superclass (if any), creates or reopens the class with
    /// `define_class`/`define_module`, then runs the body with
    /// `exec_class_body`. The whole expression evaluates to the body's last
    /// value, as in Ruby.
    fn compileClassBody(
        self: *Compiler,
        name: []const u8,
        superclass: ?ast.Node,
        body: ast.Node,
        is_module: bool,
    ) CompileError!void {
        // Ruby rejects `class`/`module` inside a method body.
        if (self.in_def) return error.UnsupportedNode;

        const name_idx = try self.addConstant(.{ .symbol = name });
        if (superclass) |sc| try self.compileNode(sc);
        if (is_module) {
            try self.emitOp(.define_module);
            try self.emitPool(name_idx);
        } else {
            try self.emitOp(.define_class);
            try self.emitPool(name_idx);
            try self.emitByte(@intFromBool(superclass != null));
        }

        const saved_in_class = self.in_class_body;
        self.in_class_body = true;
        defer self.in_class_body = saved_in_class;
        const body_idx = try self.compileFunctionBody(name, &.{}, body, false);

        try self.emitOp(.exec_class_body);
        try self.emitPool(body_idx);
    }

    /// Compiles an array literal. Without a splat it's one `build_array`.
    /// With one, the elements before the first splat are built into the
    /// array (`build_array`, possibly of 0), then each splat is compiled
    /// and spread in with `append_splat`, as is each run of plain elements
    /// after one, gathered into its own `build_array` first.
    fn compileArrayLiteral(self: *Compiler, elements: []const ast.Node) CompileError!void {
        var i: usize = 0;
        var started = false;
        while (i < elements.len or !started) {
            if (i < elements.len and elements[i] == .splat) {
                if (!started) try self.emitBuildArray(0);
                try self.compileNode(elements[i].splat.value);
                i += 1;
            } else {
                const run_start = i;
                while (i < elements.len and elements[i] != .splat) i += 1;
                for (elements[run_start..i]) |e| try self.compileNode(e);
                try self.emitBuildArray(i - run_start);
                if (!started) {
                    started = true;
                    continue;
                }
            }
            started = true;
            try self.emitOp(.append_splat);
        }
    }

    fn emitBuildArray(self: *Compiler, count: usize) CompileError!void {
        if (count > std.math.maxInt(u16)) return error.UnsupportedNode;
        try self.emitOp(.build_array);
        try self.emitU16(@intCast(count));
    }

    fn compileBinary(self: *Compiler, n: *ast.BinaryNode) CompileError!void {
        // Fold Integer-literal arithmetic (`60 * 60 + 1`) at compile time.
        if (foldInt(.{ .binary = n })) |r| return self.emitConstant(.{ .integer = r });
        try self.compileNode(n.left);
        try self.compileNode(n.right);
        try self.emitOp(binOpCode(n.op));
    }

    fn compileUnary(self: *Compiler, n: *ast.UnaryNode) CompileError!void {
        const op: OpCode = switch (n.op) {
            .neg => .negate,
            .not => .not_op,
            .bitwise_not => .bit_not,
        };
        try self.compileNode(n.operand);
        try self.emitOp(op);
    }

    fn compileLocalRead(self: *Compiler, n: *ast.LocalVariableReadNode) CompileError!void {
        const ref = try self.resolveVar(n.name) orelse return error.UndefinedVariable;
        if (ref.depth == 0) {
            try self.emitOp(.push_local);
        } else {
            try self.emitOp(.push_upvalue);
            try self.emitByte(ref.depth);
        }
        try self.emitU16(ref.slot);
    }

    fn compileLocalWrite(self: *Compiler, n: *ast.LocalVariableWriteNode) CompileError!void {
        // Inside a block, assigning a name an enclosing scope already has
        // writes that scope's local; otherwise it's this scope's.
        const ref = try self.resolveVar(n.name) orelse VarRef{ .depth = 0, .slot = try self.declareLocal(n.name) };
        try self.compileNode(n.value);
        // Assignment is itself an expression in Ruby: dup so a copy survives
        // the store's pop and remains as this node's value.
        try self.emitOp(.dup);
        try self.emitStore(ref);
    }

    fn compileCall(self: *Compiler, n: *ast.CallNode) CompileError!void {
        // `&proc` pass-through runs on the tree walker.
        if (n.block_arg != null) return error.UnsupportedNode;
        // `lambda { }`, `proc { }` and `-> { }` run on the tree walker.
        // `defined?(expr)` inspects its operand instead of running it.
        if (n.receiver == null and std.mem.eql(u8, n.method, "defined?")) return error.UnsupportedNode;
        if (n.receiver == null and n.block != null and (std.mem.eql(u8, n.method, "lambda") or std.mem.eql(u8, n.method, "proc"))) return error.UnsupportedNode;
        // `Parent::Name` (`::Name` has `Object` as its parent).
        if (n.constant_path) {
            try self.compileNode(n.receiver.?);
            try self.emitNamed(.push_scoped_constant, n.method);
            return;
        }
        if (n.receiver == null and n.block == null) {
            if (std.mem.eql(u8, n.method, "block_given?") and n.args.len == 0) {
                try self.emitOp(.block_given);
                return;
            }
            if ((std.mem.eql(u8, n.method, "raise") or std.mem.eql(u8, n.method, "fail")) and n.args.len <= 2) {
                for (n.args) |arg| try self.compileNode(arg);
                try self.emitOp(.build_exception);
                try self.emitByte(@intCast(n.args.len));
                try self.emitOp(.raise);
                return;
            }
        }
        var spread = false;
        for (n.args) |arg| if (arg == .splat) {
            spread = true;
        };
        if (n.args.len > std.math.maxInt(u8)) return error.UnsupportedNode;
        const block: ?*ast.BlockNode = if (n.block) |b| switch (b) {
            .block => |blk| blk,
            else => return error.UnsupportedNode, // e.g. `&blk`
        } else null;

        if (n.args.len > instructions.MAX_CALL_ARGS) return error.UnsupportedNode;
        // A `break` in the block ends this call: it is caught by a handler
        // registered before anything of the call is on the stack.
        const break_handler: ?usize = if (block) |blk| if (blockHasBreak(blk.body)) blk: {
            const offset = try self.emitBreakHandler();
            try self.handler_scopes.append(self.allocator, .rescue);
            break :blk offset;
        } else null else null;
        if (n.receiver) |receiver| {
            try self.compileNode(receiver);
        } else {
            // Bare calls are implicit-self method calls in Ruby.
            try self.emitOp(.push_self);
        }
        if (spread) {
            // `f(*a, b)`: gather the arguments into an Array, then spread it.
            try self.compileArrayLiteral(n.args);
            try self.emitOp(.spread_args);
        } else for (n.args) |arg| try self.compileNode(arg);
        if (block) |blk| {
            self.pending_break = break_handler != null;
            try self.compileBlock(blk);
        }

        if (block == null and scopedCall(n.method)) try self.emitScopeHint();
        const name_idx = try self.addConstant(.{ .symbol = n.method });
        try self.emitOp(if (block != null) .call_method_block else .call_method);
        try self.emitPool(name_idx);
        const implicit: u8 = if (n.receiver == null) instructions.IMPLICIT_SELF else 0;
        try self.emitByte((if (spread) 0 else @as(u8, @intCast(n.args.len))) | implicit);

        if (break_handler) |handler| {
            // ```
            //     pop_handler; jump done
            // handler:                         ; the BreakSignal is on the stack
            //     break_value
            // done:
            // ```
            _ = self.handler_scopes.pop();
            try self.emitOp(.pop_handler);
            const done = try self.emitJump(.jump);
            try self.patchJump(handler);
            try self.emitOp(.break_value);
            try self.patchJump(done);
        }
    }

    /// `push_handler BREAK_CLASS, <placeholder>`, returning the handler
    /// offset operand's position for `patchJump`.
    fn emitBreakHandler(self: *Compiler) CompileError!usize {
        try self.emitOp(.push_handler);
        try self.emitPool(instructions.BREAK_CLASS);
        const offset = self.chunk.code.items.len;
        try self.emitU32(0);
        return offset;
    }

    /// Whether `node`, a block's body, has a `break` that ends the block's
    /// call (`.brk`), or `node`, a method's body, has a block with a `return`
    /// that returns from the method (`.ret`). A `break` in a loop or a nested
    /// block or definition isn't the block's; a nested definition's `return`
    /// isn't the method's.
    const JumpKind = enum { brk, ret };

    fn hasJump(comptime kind: JumpKind, node: ast.Node, in_block: bool) bool {
        return switch (node) {
            .break_node => kind == .brk,
            .return_node => |r| kind == .ret and (in_block or (if (r.value) |v| hasJump(kind, v, false) else false)),
            .block => |b| if (kind == .ret) hasJump(kind, b.body, true) else false,
            .def, .class_def, .module_def => false,
            inline .while_node, .for_node => |ptr| if (kind == .brk) false else anyJump(kind, ptr.*, in_block),
            inline else => |ptr| if (@typeInfo(@TypeOf(ptr)) == .pointer) anyJump(kind, ptr.*, in_block) else false,
        };
    }

    fn blockHasBreak(body: ast.Node) bool {
        return hasJump(.brk, body, false);
    }

    fn anyJump(comptime kind: JumpKind, v: anytype, in_block: bool) bool {
        const T = @TypeOf(v);
        if (T == ast.Node) return hasJump(kind, v, in_block);
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                inline for (info.fields) |field| {
                    if (anyJump(kind, @field(v, field.name), in_block)) return true;
                }
                return false;
            },
            .optional => return if (v) |inner| anyJump(kind, inner, in_block) else false,
            .pointer => |info| switch (info.size) {
                .slice => {
                    if (@typeInfo(info.child) == .int) return false;
                    for (v) |item| if (anyJump(kind, item, in_block)) return true;
                    return false;
                },
                .one => return if (@typeInfo(info.child) == .@"struct") anyJump(kind, v.*, in_block) else false,
                else => return false,
            },
            .@"union" => switch (v) {
                inline else => |inner| return anyJump(kind, inner, in_block),
            },
            else => return false,
        }
    }


    /// Whether a call of `name` evaluates code at run time, and so needs
    /// to know the variables in scope (see `scope_hint`).
    fn scopedCall(name: []const u8) bool {
        for ([_][]const u8{ "eval", "binding", "local_variables", "instance_eval", "class_eval", "module_eval" }) |scoped| {
            if (std.mem.eql(u8, name, scoped)) return true;
        }
        return false;
    }

    /// Emits a `scope_hint` for the scopes visible here: the current one's
    /// variables, then each enclosing block's.
    fn emitScopeHint(self: *Compiler) CompileError!void {
        var text: std.ArrayListUnmanaged(u8) = .empty;
        defer text.deinit(self.allocator);
        try self.appendScope(&text, self.locals.items);
        var i = self.outer_scopes.items.len;
        while (i > 0) {
            i -= 1;
            text.append(self.allocator, instructions.scope_separator) catch return error.OutOfMemory;
            try self.appendScope(&text, self.outer_scopes.items[i].items);
        }
        // The constant pool keeps the slice it's given, so it needs a copy
        // that lasts as long as the code (`names`).
        const kept = self.names.allocator().dupe(u8, text.items) catch return error.OutOfMemory;
        const idx = try self.addConstant(.{ .string = kept });
        try self.emitOp(.scope_hint);
        try self.emitPool(idx);
    }

    fn appendScope(self: *Compiler, text: *std.ArrayListUnmanaged(u8), names: []const []const u8) CompileError!void {
        for (names, 0..) |name, i| {
            if (i > 0) text.append(self.allocator, instructions.name_separator) catch return error.OutOfMemory;
            text.appendSlice(self.allocator, name) catch return error.OutOfMemory;
        }
    }

    /// Compile `node`, code `eval` runs, onto the end of `chunk` (see
    /// `compileOnto`) as the body of a block written where `scopes` are in
    /// scope (innermost first, each its variables' names in slot order),
    /// so that it reads and writes those variables as a block's upvalues.
    /// Ends in `return_block`. The variables it introduces are its own.
    pub fn compileEval(
        allocator: std.mem.Allocator,
        chunk: *Chunk,
        node: ast.Node,
        file: []const u8,
        names: *std.ArrayListUnmanaged(std.heap.ArenaAllocator),
        scopes: []const []const []const u8,
    ) CompileError!usize {
        var c = Compiler.init(allocator);
        defer {
            c.chunk = .{};
            c.deinit();
        }
        c.chunk = chunk.*;
        const start = c.chunk.code.items.len;
        const lines_len = c.chunk.lines.items.len;
        const files_len = c.chunk.files.items.len;
        const compiled = c.compileEvalBody(node, file, start, scopes);
        if (compiled) {
            names.append(allocator, c.names) catch return error.OutOfMemory;
            c.names = std.heap.ArenaAllocator.init(allocator);
        } else |_| {
            c.chunk.code.shrinkRetainingCapacity(start);
            c.chunk.lines.shrinkRetainingCapacity(lines_len);
            c.chunk.files.shrinkRetainingCapacity(files_len);
        }
        chunk.* = c.chunk;
        try compiled;
        return start;
    }

    fn compileEvalBody(self: *Compiler, node: ast.Node, file: []const u8, start: usize, scopes: []const []const []const u8) CompileError!void {
        try self.chunk.files.append(self.allocator, .{ .offset = @intCast(start), .name = file });
        var i = scopes.len;
        while (i > 0) {
            i -= 1;
            var scope: std.ArrayListUnmanaged([]const u8) = .empty;
            errdefer scope.deinit(self.allocator);
            scope.appendSlice(self.allocator, scopes[i]) catch return error.OutOfMemory;
            try self.outer_scopes.append(self.allocator, scope);
        }
        self.block_handler_base = 0;
        try self.compileProgram(node);
        try self.emitOp(.return_block);
    }

    /// Compiles `super`, `super(args)` and `super(args) { block }`:
    /// `push_self`, the explicit arguments, the block, then `invoke_super`.
    /// Bare `super` pushes no arguments: the VM passes on the method's own
    /// (see `instructions.zig`). `super` outside a `def` (at the top level
    /// or in a class body), or with a `&blk` argument, is rejected.
    fn compileSuper(self: *Compiler, n: *ast.SuperNode) CompileError!void {
        if (!self.in_def) return error.UnsupportedNode;
        if (n.args.len > std.math.maxInt(u8)) return error.UnsupportedNode;
        const block: ?*ast.BlockNode = if (n.block) |b| switch (b) {
            .block => |blk| blk,
            else => return error.UnsupportedNode,
        } else null;

        try self.emitOp(.push_self);
        for (n.args) |arg| try self.compileNode(arg);
        if (block) |blk| try self.compileBlock(blk);
        var flags: u8 = 0;
        if (block != null) flags |= instructions.SUPER_HAS_BLOCK;
        if (n.forward_args) flags |= instructions.SUPER_FORWARD;
        try self.emitOp(.invoke_super);
        try self.emitByte(@intCast(n.args.len));
        try self.emitByte(flags);
    }

    /// Compiles a block literal inline behind a `jump` (like a `def`
    /// body), ending in `return_block`, and emits a `push_const` of the
    /// resulting `.closure` constant for the call that passes it. The body
    /// gets its own locals table, with the enclosing scope's pushed onto
    /// `outer_scopes` so it can still reach those locals as upvalues.
    fn compileBlock(self: *Compiler, n: *ast.BlockNode) CompileError!void {
        for (n.params) |p| {
            if (p.kind != .positional or p.default_value != null) return error.UnsupportedNode;
        }
        if (n.params.len > std.math.maxInt(u8)) return error.UnsupportedNode;

        const skip_jump = try self.emitJump(.jump);
        const start_ip = self.chunk.code.items.len;
        {
            try self.outer_scopes.append(self.allocator, self.locals);
            const saved_reserved = self.reserved_locals;
            const saved_retry = self.retry_target;
            const saved_loops = self.loops;
            const saved_block_base = self.block_handler_base;
            const saved_break_ok = self.break_ok;
            self.break_ok = self.pending_break;
            self.pending_break = false;
            self.locals = .empty;
            self.retry_target = null; // `retry` inside a block is invalid
            // A loop around the block isn't the block's: `break`/`next`
            // in the block act on the block (see `compileNext`).
            self.loops = .empty;
            self.block_handler_base = self.handler_scopes.items.len;
            defer {
                self.locals.deinit(self.allocator);
                self.locals = self.outer_scopes.pop().?;
                self.reserved_locals = saved_reserved;
                self.retry_target = saved_retry;
                self.loops.deinit(self.allocator); // empty: each loop pops itself
                self.loops = saved_loops;
                self.block_handler_base = saved_block_base;
                self.break_ok = saved_break_ok;
            }
            self.reserved_locals = n.params.len;
            for (n.params) |p| _ = try self.declareLocal(p.name);
            try self.reserveLocals(n.body);
            try self.compileNode(n.body);
            try self.emitOp(.return_block);
        }
        try self.patchJump(skip_jump);

        const idx = try self.chunk.constants.addClosure(self.allocator, .{
            .params = n.params,
            .body = undefined, // interpreted only by the tree-walker; the VM jumps to bytecode_start
            .env = undefined, // the VM tracks a block's scope through its frames instead
            .bytecode_start = start_ip,
        });
        try self.emitOp(.push_const);
        try self.emitPool(idx);
    }

    /// Emits `push_handler CATCH_ALL_CLASS, <placeholder>`, returning the
    /// handler-offset operand's position for `patchJump`.
    fn emitCatchAllHandler(self: *Compiler) CompileError!usize {
        try self.emitOp(.push_handler);
        try self.emitPool(instructions.CATCH_ALL_CLASS);
        const offset = self.chunk.code.items.len;
        try self.emitU32(0);
        return offset;
    }

    /// Compiles `node` with `retry` disallowed, as in a protected region
    /// or an `ensure` body (jumping out of either would leave its handler
    /// registered).
    fn compileWithoutRetry(self: *Compiler, node: ast.Node) CompileError!void {
        const saved = self.retry_target;
        self.retry_target = null;
        defer self.retry_target = saved;
        try self.compileNode(node);
    }

    /// Compiles `begin body [rescue ...] [else ...] [ensure ...] end`
    /// (also the implicit one around a `def` body with `rescue`):
    ///
    /// ```
    ///     push_handler CATCH_ALL, ensure_h     ; if ensure
    /// retry:
    ///     push_handler CATCH_ALL, rescue_h     ; if rescue
    ///     <body>
    ///     pop_handler                          ; if rescue
    ///     pop; <else>                          ; if else
    ///     jump done
    /// rescue_h:                                ; exception on the stack
    ///     <class>; match_exception; jump_if_true clause_1   ; per class
    ///     jump next_1
    /// clause_1:
    ///     set_local e | pop
    ///     <clause body>                        ; `retry` jumps to retry:
    ///     jump done
    /// next_1: ...                              ; later clauses
    ///     raise                                ; nothing matched
    /// done:
    ///     pop_handler; <ensure>; pop; jump end ; if ensure
    /// ensure_h:
    ///     <ensure>; pop; raise
    /// end:
    /// ```
    ///
    /// A bare `rescue` matches `StandardError`. The expression's value is
    /// the body's (or `else`'s, when given) or the matching clause's; the
    /// `ensure` code's is discarded.
    fn compileBegin(self: *Compiler, n: *ast.BeginNode) CompileError!void {
        const ensure_handler: ?usize = if (n.ensure_branch) |ensure| blk: {
            const offset = try self.emitCatchAllHandler();
            try self.handler_scopes.append(self.allocator, .{ .ensure = ensure.body });
            break :blk offset;
        } else null;

        if (n.rescues.len == 0) {
            try self.compileWithoutRetry(n.body);
            if (n.else_branch) |e| {
                try self.emitOp(.pop);
                try self.compileWithoutRetry(e);
            }
        } else {
            try self.compileRescue(n);
        }

        if (n.ensure_branch) |ensure| {
            _ = self.handler_scopes.pop();
            try self.emitOp(.pop_handler);
            try self.compileWithoutRetry(ensure.body);
            try self.emitOp(.pop);
            const end_jump = try self.emitJump(.jump);
            try self.patchJump(ensure_handler.?);
            try self.compileWithoutRetry(ensure.body);
            try self.emitOp(.pop);
            try self.emitOp(.raise);
            try self.patchJump(end_jump);
        }
    }

    /// The `rescue` part of `compileBegin`'s layout, from `retry:` to `done:`.
    fn compileRescue(self: *Compiler, n: *ast.BeginNode) CompileError!void {
        const retry_target = self.chunk.code.items.len;
        const rescue_handler = try self.emitCatchAllHandler();
        try self.handler_scopes.append(self.allocator, .rescue);
        try self.compileWithoutRetry(n.body);
        _ = self.handler_scopes.pop();
        try self.emitOp(.pop_handler);
        if (n.else_branch) |e| {
            try self.emitOp(.pop);
            try self.compileWithoutRetry(e);
        }

        var done_jumps: std.ArrayListUnmanaged(usize) = .empty;
        defer done_jumps.deinit(self.allocator);
        var clause_jumps: std.ArrayListUnmanaged(usize) = .empty;
        defer clause_jumps.deinit(self.allocator);

        try done_jumps.append(self.allocator, try self.emitJump(.jump));
        try self.patchJump(rescue_handler);

        for (n.rescues) |clause| {
            clause_jumps.clearRetainingCapacity();
            if (clause.exceptions.len == 0) {
                try self.emitNamed(.push_constant, "StandardError");
                try self.emitOp(.match_exception);
                try clause_jumps.append(self.allocator, try self.emitJump(.jump_if_true));
            }
            for (clause.exceptions) |class_node| {
                try self.compileNode(class_node);
                try self.emitOp(.match_exception);
                try clause_jumps.append(self.allocator, try self.emitJump(.jump_if_true));
            }
            const next_clause = try self.emitJump(.jump);
            for (clause_jumps.items) |offset| try self.patchJump(offset);

            if (clause.variable) |v| {
                // Reserved by `reserveLocals`, so it resolves.
                const ref = try self.resolveVar(v.name) orelse VarRef{ .depth = 0, .slot = try self.declareLocal(v.name) };
                try self.emitStore(ref);
            } else {
                try self.emitOp(.pop);
            }
            {
                const saved = self.retry_target;
                self.retry_target = retry_target;
                defer self.retry_target = saved;
                try self.compileNode(clause.body);
            }
            try done_jumps.append(self.allocator, try self.emitJump(.jump));
            try self.patchJump(next_clause);
        }
        try self.emitOp(.raise);

        for (done_jumps.items) |offset| try self.patchJump(offset);
    }

    /// Compiles `def name(params) body end`. The body is emitted inline in
    /// the same chunk, guarded by a `jump` so normal execution steps over
    /// it, and closed off with an explicit `return_op` so the VM has a
    /// fixed entry point to jump to. Params get their own fresh locals
    /// table (slots 0..params.len-1) so the function's locals don't
    /// collide with the enclosing scope's.
    ///
    /// Every `def` emits `define_method`, which installs the method on the
    /// current `self` at runtime: the class inside a class body, or, at the
    /// top level, `Object` (as a private method). Calls to it go through
    /// `call_method` like any other, so a later `def` of the same name, in
    /// this file or one it requires, takes over.
    ///
    /// Every parameter kind is supported: required and optional
    /// positionals, `*rest`, required ones after it, required and optional
    /// keywords, `**kwrest` and `&block`. The VM binds them (see
    /// `vm/args.zig`) and the body's prologue evaluates missing defaults.
    /// `def self.foo` defines a class method in a class or module body and
    /// a top-level method at the top level. A `def` nested in another is
    /// rejected, as is a default on a parameter past the 64th.
    fn compileDef(self: *Compiler, n: *ast.DefNode) CompileError!void {
        if (self.in_def) return error.UnsupportedNode;
        if (n.params.len > std.math.maxInt(u8)) return error.UnsupportedNode;
        for (n.params, 0..) |p, i| {
            if (p.default_value != null and i >= 64) return error.UnsupportedNode;
        }

        const func_idx = try self.compileFunctionBody(n.name, n.params, n.body, true);

        if (n.receiver) |recv| {
            // `def obj.name`: the receiver is evaluated, then the method is
            // installed on it.
            try self.compileNode(recv);
            try self.emitOp(.define_singleton_on);
            try self.emitPool(func_idx);
            try self.emitConstant(.{ .symbol = n.name });
            return;
        }

        try self.emitOp(.define_method);
        try self.emitPool(func_idx);
        try self.emitByte(@intFromBool(n.kind == .singleton));

        // `def` is itself an expression in Ruby, evaluating to a symbol of
        // the method name.
        try self.emitConstant(.{ .symbol = n.name });
    }

    /// Compiles `return [value]` inside a `def` body: on the way out, pops
    /// the handler of each `begin` it leaves, innermost first, running the
    /// `ensure` code of those that have one (with the return value kept
    /// beneath it), then returns. The VM's `return_op` discards the frame's
    /// other temporaries. `return` outside a method, or inside a block
    /// (which would return from the method the block was written in), is
    /// rejected.
    fn compileReturn(self: *Compiler, n: *ast.ReturnNode) CompileError!void {
        if (!self.in_def) return error.UnsupportedNode;
        if (self.outer_scopes.items.len > 0) {
            // In a block: returns from the method it was written in.
            if (!self.return_ok) return error.UnsupportedNode;
            if (n.value) |v| try self.compileNode(v) else try self.emitOp(.push_nil);
            try self.emitOp(.return_method);
            return;
        }
        if (n.value) |v| try self.compileNode(v) else try self.emitOp(.push_nil);
        try self.emitUnwindHandlers(0);
        try self.emitOp(.return_op);
    }

    /// Pops the handlers of the `begin` blocks a jump leaves (those past
    /// `down_to` in `handler_scopes`), innermost first, running the
    /// `ensure` code of those that have one, with the value on top of the
    /// stack kept beneath it.
    fn emitUnwindHandlers(self: *Compiler, down_to: usize) CompileError!void {
        var i = self.handler_scopes.items.len;
        while (i > down_to) {
            i -= 1;
            try self.emitOp(.pop_handler);
            switch (self.handler_scopes.items[i]) {
                .rescue => {},
                .ensure => |body| {
                    // The ensure code runs under the handlers outside its
                    // `begin` only (a `return` in it unwinds just those).
                    const inner = try self.allocator.dupe(HandlerScope, self.handler_scopes.items[i..]);
                    defer self.allocator.free(inner);
                    self.handler_scopes.shrinkRetainingCapacity(i);
                    defer self.handler_scopes.appendSliceAssumeCapacity(inner);
                    try self.compileWithoutRetry(body);
                    try self.emitOp(.pop);
                },
            }
        }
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

    /// Compiles `while`/`until` (and `begin ... end while`, which skips
    /// the first check):
    ///
    /// ```
    ///     mark_stack loop
    ///     jump body                     ; do-while only
    /// cond:                             ; `next` jumps here
    ///     <condition>; jump_if_false end
    /// body:                             ; `redo` jumps here
    ///     <body>; pop; jump cond
    /// end:
    ///     push_nil                      ; `while` evaluates to nil...
    /// after:                            ; ...or to a `break`'s value
    /// ```
    fn compileWhile(self: *Compiler, n: *ast.WhileNode) CompileError!void {
        const mark_slot = try self.hiddenSlot(n, "loop");
        try self.emitOp(.mark_stack);
        try self.emitU16(mark_slot);
        const skip_check: ?usize = if (n.do_while) try self.emitJump(.jump) else null;

        const loop_start = self.chunk.code.items.len;
        try self.compileNode(n.condition);
        const end_jump = try self.emitJump(.jump_if_false);
        if (skip_check) |offset| try self.patchJump(offset);

        try self.loops.append(self.allocator, .{
            .mark_slot = mark_slot,
            .handler_depth = self.handler_scopes.items.len,
            .redo_target = self.chunk.code.items.len,
            .next_target = loop_start,
        });
        var loop = blk: {
            errdefer {
                var failed = self.loops.pop().?;
                failed.deinit(self.allocator);
            }
            try self.compileNode(n.body);
            break :blk self.loops.pop().?;
        };
        defer loop.deinit(self.allocator);
        try self.emitOp(.pop); // discard each iteration's body value
        try self.emitJumpTo(loop_start);

        try self.patchJump(end_jump);
        try self.emitOp(.push_nil); // `while` evaluates to nil, matching Ruby
        for (loop.break_jumps.items) |offset| try self.patchJump(offset);
    }

    /// Compiles `for vars in iterable ... end` like the tree-walker's
    /// `evalFor`: walks `iterable.to_a` by index, assigning each element to
    /// the loop variables (the enclosing scope's), and evaluates to
    /// `iterable` (or a `break`'s value):
    ///
    /// ```
    ///     <iterable>; set_local value
    ///     push_local value; call_method to_a 0; set_local list
    ///     push_const 0; set_local index
    ///     mark_stack loop
    /// cond:
    ///     push_local index; push_local list; call_method size 0; lt
    ///     jump_if_false end
    ///     push_local list; push_local index; call_method [] 1
    ///     <assign the element to vars>
    /// body:                             ; `redo` jumps here
    ///     <body>; pop
    /// step:                             ; `next` jumps here
    ///     push_local index; push_const 1; add; set_local index; jump cond
    /// end:
    ///     push_local value
    /// after:                            ; a `break` jumps here
    /// ```
    fn compileFor(self: *Compiler, n: *ast.ForNode) CompileError!void {
        if (n.vars.len == 0 or n.vars.len > std.math.maxInt(u8)) return error.UnsupportedNode;
        const value_slot = try self.hiddenSlot(n, "for-value");
        const list_slot = try self.hiddenSlot(n, "for-list");
        const index_slot = try self.hiddenSlot(n, "for-index");
        const mark_slot = try self.hiddenSlot(n, "loop");
        var var_refs: std.ArrayListUnmanaged(VarRef) = .empty;
        defer var_refs.deinit(self.allocator);
        for (n.vars) |v| {
            const ref = try self.resolveVar(v.name) orelse VarRef{ .depth = 0, .slot = try self.declareLocal(v.name) };
            try var_refs.append(self.allocator, ref);
        }

        try self.compileNode(n.iterable);
        try self.emitLocal(.set_local, value_slot);
        try self.emitLocal(.push_local, value_slot);
        try self.emitCallMethod("to_a", 0);
        try self.emitLocal(.set_local, list_slot);
        try self.emitConstant(.{ .integer = 0 });
        try self.emitLocal(.set_local, index_slot);
        try self.emitLocal(.mark_stack, mark_slot);

        const loop_start = self.chunk.code.items.len;
        try self.emitLocal(.push_local, index_slot);
        try self.emitLocal(.push_local, list_slot);
        try self.emitCallMethod("size", 0);
        try self.emitOp(.lt);
        const end_jump = try self.emitJump(.jump_if_false);
        try self.emitLocal(.push_local, list_slot);
        try self.emitLocal(.push_local, index_slot);
        try self.emitCallMethod("[]", 1);
        if (var_refs.items.len == 1) {
            try self.emitStore(var_refs.items[0]);
        } else {
            try self.emitOp(.destructure);
            try self.emitByte(@intCast(var_refs.items.len));
            try self.emitByte(0);
            try self.emitByte(0);
            for (var_refs.items) |ref| try self.emitStore(ref);
        }

        try self.loops.append(self.allocator, .{
            .mark_slot = mark_slot,
            .handler_depth = self.handler_scopes.items.len,
            .redo_target = self.chunk.code.items.len,
            .next_target = null,
        });
        var loop = blk: {
            errdefer {
                var failed = self.loops.pop().?;
                failed.deinit(self.allocator);
            }
            try self.compileNode(n.body);
            break :blk self.loops.pop().?;
        };
        defer loop.deinit(self.allocator);
        try self.emitOp(.pop);

        for (loop.next_jumps.items) |offset| try self.patchJump(offset);
        try self.emitLocal(.push_local, index_slot);
        try self.emitConstant(.{ .integer = 1 });
        try self.emitOp(.add);
        try self.emitLocal(.set_local, index_slot);
        try self.emitJumpTo(loop_start);

        try self.patchJump(end_jump);
        try self.emitLocal(.push_local, value_slot);
        for (loop.break_jumps.items) |offset| try self.patchJump(offset);
    }

    /// Emits `op` (`push_local`, `set_local`, `mark_stack`, ...) with a
    /// local slot operand.
    fn emitLocal(self: *Compiler, op: OpCode, slot: u16) CompileError!void {
        try self.emitOp(op);
        try self.emitU16(slot);
    }

    fn emitCallMethod(self: *Compiler, name: []const u8, argc: u8) CompileError!void {
        const idx = try self.addConstant(.{ .symbol = name });
        try self.emitOp(.call_method);
        try self.emitPool(idx);
        try self.emitByte(argc);
    }

    /// Emits a `jump` back to `target`, which is already compiled.
    fn emitJumpTo(self: *Compiler, target: usize) CompileError!void {
        try self.emitOp(.jump);
        try self.emitTarget(target);
    }

    /// The innermost loop a `break`/`next`/`redo` here acts on, or `null`
    /// if there's none in the current `def` or block body.
    fn innermostLoop(self: *Compiler) ?*LoopScope {
        if (self.loops.items.len == 0) return null;
        return &self.loops.items[self.loops.items.len - 1];
    }

    /// `break [value]`: ends the innermost loop with `value` (or `nil`).
    /// Drops the temporaries of any expression it's in, leaves the
    /// `begin` blocks between it and the loop (running their `ensure`
    /// code), then jumps past the loop's own end value. A `break` in a
    /// block (which would end the method call the block was passed to) is
    /// rejected.
    fn compileBreak(self: *Compiler, n: *ast.BreakNode) CompileError!void {
        const loop = self.innermostLoop() orelse {
            // In a block: ends the call the block was given to (`break_block`).
            if (!self.break_ok) return error.UnsupportedNode;
            if (n.value) |v| try self.compileNode(v) else try self.emitOp(.push_nil);
            try self.emitOp(.break_block);
            return;
        };
        try self.emitLocal(.reset_stack, loop.mark_slot);
        if (n.value) |v| try self.compileNode(v) else try self.emitOp(.push_nil);
        // `compileNode` may have grown `loops`; look the loop up again.
        const depth = self.innermostLoop().?.handler_depth;
        try self.emitUnwindHandlers(depth);
        const offset = try self.emitJump(.jump);
        try self.innermostLoop().?.break_jumps.append(self.allocator, offset);
    }

    /// `next [value]`: in a loop, starts its next iteration (the value is
    /// evaluated and dropped); in a block, ends this run of the block with
    /// `value` (or `nil`). Either way it first leaves the `begin` blocks
    /// it's in, back to the loop or block, running their `ensure` code.
    fn compileNext(self: *Compiler, n: *ast.NextNode) CompileError!void {
        if (self.innermostLoop()) |loop| {
            try self.emitLocal(.reset_stack, loop.mark_slot);
            if (n.value) |v| {
                try self.compileNode(v);
                try self.emitOp(.pop);
            }
            const current = self.innermostLoop().?;
            try self.emitUnwindHandlers(current.handler_depth);
            if (current.next_target) |target| {
                try self.emitJumpTo(target);
            } else {
                const offset = try self.emitJump(.jump);
                try self.innermostLoop().?.next_jumps.append(self.allocator, offset);
            }
            return;
        }
        const base = self.block_handler_base orelse return error.UnsupportedNode;
        if (n.value) |v| try self.compileNode(v) else try self.emitOp(.push_nil);
        try self.emitUnwindHandlers(base);
        try self.emitOp(.return_block); // drops the block's temporaries
    }

    /// `redo`: restarts the innermost loop's body, skipping its condition.
    fn compileRedo(self: *Compiler) CompileError!void {
        const loop = self.innermostLoop() orelse return error.UnsupportedNode;
        try self.emitLocal(.reset_stack, loop.mark_slot);
        try self.emitUnwindHandlers(loop.handler_depth);
        try self.emitJumpTo(loop.redo_target);
    }

    /// `left && right` (`jump_op` `jump_if_false`) or `left || right`
    /// (`jump_if_true`): the right side runs only when the left doesn't
    /// decide the result; the result is whichever side ran last.
    fn compileShortCircuit(self: *Compiler, left: ast.Node, right: ast.Node, jump_op: OpCode) CompileError!void {
        try self.compileNode(left);
        try self.emitOp(.dup);
        const end_jump = try self.emitJump(jump_op);
        try self.emitOp(.pop);
        try self.compileNode(right);
        try self.patchJump(end_jump);
    }

    /// Compiles `case [subject] when ... end`, testing each condition in
    /// turn with `condition === subject` (an ordinary `===` call), or with
    /// no subject, for truthiness. The subject waits in a hidden local.
    /// `when *list` is rejected.
    fn compileCase(self: *Compiler, n: *ast.CaseNode) CompileError!void {
        const subject_slot: ?u16 = if (n.expression) |e| blk: {
            const slot = try self.hiddenSlot(n, "case");
            try self.compileNode(e);
            try self.emitLocal(.set_local, slot);
            break :blk slot;
        } else null;

        var end_jumps: std.ArrayListUnmanaged(usize) = .empty;
        defer end_jumps.deinit(self.allocator);
        var body_jumps: std.ArrayListUnmanaged(usize) = .empty;
        defer body_jumps.deinit(self.allocator);

        for (n.whens) |when| {
            body_jumps.clearRetainingCapacity();
            for (when.conditions) |condition| {
                if (condition == .splat) return error.UnsupportedNode;
                try self.compileNode(condition);
                if (subject_slot) |slot| {
                    try self.emitLocal(.push_local, slot);
                    try self.emitCallMethod("===", 1);
                }
                try body_jumps.append(self.allocator, try self.emitJump(.jump_if_true));
            }
            const next_when = try self.emitJump(.jump);
            for (body_jumps.items) |offset| try self.patchJump(offset);
            try self.compileNode(when.body);
            try end_jumps.append(self.allocator, try self.emitJump(.jump));
            try self.patchJump(next_when);
        }
        if (n.else_branch) |e| try self.compileNode(e) else try self.emitOp(.push_nil);
        for (end_jumps.items) |offset| try self.patchJump(offset);
    }

    /// Compiles `case subject in pattern [if|unless guard] ... end` (and
    /// the one-line `subject in pattern` / `subject => pattern`, which the
    /// translator turns into one; see `ast.CaseMatchNode`). The subject
    /// waits in a hidden local, and each clause pushes it and matches it
    /// with `compilePattern`. Every way a clause can fail (its pattern or
    /// its guard) jumps to a label that cuts the stack back to its height
    /// at the start of the `case` (`reset_stack`) and tries the next
    /// clause. With no clause matching and no `else`, it raises
    /// `NoMatchingPatternError`.
    ///
    /// ```
    ///     <subject>; set_local case; mark_stack case-mark
    ///     push_local case; <pattern>; [<guard>; jump_if_false/true F]
    ///     <body>; jump end
    /// F:  reset_stack case-mark          (each failed test jumps here)
    ///     ... next clause ...
    ///     <else> | raise NoMatchingPatternError
    /// end:
    /// ```
    fn compileCaseMatch(self: *Compiler, n: *ast.CaseMatchNode) CompileError!void {
        const subject_slot = try self.hiddenSlot(n, "case");
        const mark_slot = try self.hiddenSlot(n, "case-mark");
        try self.compileNode(n.expression);
        try self.emitLocal(.set_local, subject_slot);
        try self.emitLocal(.mark_stack, mark_slot);

        var end_jumps: std.ArrayListUnmanaged(usize) = .empty;
        defer end_jumps.deinit(self.allocator);
        var fails: std.ArrayListUnmanaged(usize) = .empty;
        defer fails.deinit(self.allocator);

        for (n.clauses) |*clause| {
            fails.clearRetainingCapacity();
            try self.emitLocal(.push_local, subject_slot);
            try self.compilePattern(&clause.pattern, &fails);
            if (clause.guard) |guard| {
                try self.compileNode(guard);
                try fails.append(self.allocator, try self.emitJump(if (clause.guard_unless) .jump_if_true else .jump_if_false));
            }
            try self.compileNode(clause.body);
            try end_jumps.append(self.allocator, try self.emitJump(.jump));
            for (fails.items) |offset| try self.patchJump(offset);
            try self.emitLocal(.reset_stack, mark_slot);
        }
        if (n.else_branch) |e| {
            try self.compileNode(e);
        } else {
            try self.emitNamed(.push_constant, "NoMatchingPatternError");
            try self.emitConstant(.{ .string = "no matching pattern" });
            try self.emitOp(.build_exception);
            try self.emitByte(2);
            try self.emitOp(.raise);
        }
        for (end_jumps.items) |offset| try self.patchJump(offset);
    }

    /// Matches the value on top of the stack against `pattern`. When it
    /// matches, the value has been popped and the pattern's variables
    /// assigned; when it doesn't, control jumps (with whatever temporaries
    /// are on the stack) to one of the jumps appended to `fails`, whose
    /// target must `reset_stack`.
    fn compilePattern(self: *Compiler, pattern: *const ast.Pattern, fails: *std.ArrayListUnmanaged(usize)) CompileError!void {
        switch (pattern.*) {
            .value => |expr| try self.compilePatternTest(expr, fails),
            .binding => |name| try self.emitStoreName(name),
            .wildcard => try self.emitOp(.pop),
            .capture => |c| {
                try self.emitOp(.dup);
                try self.compilePattern(c.pattern, fails);
                try self.emitStoreName(c.name);
            },
            .array => |*p| {
                if (p.constant) |c| try self.compileConstantTest(c, fails);
                const fixed = p.requireds.len + p.posts.len;
                if (fixed > std.math.maxInt(u8)) return error.UnsupportedNode;
                try self.emitOp(.deconstruct);
                try self.emitMatchLength(fixed, p.has_rest, false, fails);
                for (p.requireds, 0..) |*element, i| {
                    try self.emitOp(.dup);
                    try self.emitConstant(.{ .integer = @intCast(i) });
                    try self.emitCallMethod("[]", 1);
                    try self.compilePattern(element, fails);
                }
                for (p.posts, 0..) |*element, j| {
                    try self.emitOp(.dup);
                    try self.emitConstant(.{ .integer = -@as(i64, @intCast(p.posts.len - j)) });
                    try self.emitCallMethod("[]", 1);
                    try self.compilePattern(element, fails);
                }
                if (p.rest) |name| {
                    try self.emitOp(.dup);
                    try self.emitConstant(.{ .integer = @intCast(p.requireds.len) });
                    try self.emitConstant(.{ .integer = @intCast(p.posts.len) });
                    try self.emitOp(.slice_array);
                    try self.emitStoreName(name);
                }
                try self.emitOp(.pop);
            },
            .hash => |*p| {
                if (p.constant) |c| try self.compileConstantTest(c, fails);
                if (p.entries.len > std.math.maxInt(u8)) return error.UnsupportedNode;
                // `deconstruct_keys` gets the keys, or `nil` with `**rest`.
                switch (p.rest) {
                    .any, .binding => try self.emitOp(.push_nil),
                    .none, .forbidden => try self.emitPatternKeys(p.entries),
                }
                try self.emitOp(.deconstruct_keys);
                const exact = p.rest == .forbidden or (p.entries.len == 0 and p.rest == .none);
                try self.emitMatchLength(if (exact) p.entries.len else 0, !exact, true, fails);
                for (p.entries) |*entry| {
                    try self.emitOp(.dup);
                    try self.compileNode(entry.key);
                    try self.emitOp(.match_key);
                    try fails.append(self.allocator, try self.emitJump(.jump_if_false));
                    try self.compilePattern(&entry.pattern, fails);
                }
                if (p.rest == .binding) {
                    try self.emitOp(.dup);
                    try self.emitPatternKeys(p.entries);
                    try self.emitOp(.hash_except);
                    try self.emitStoreName(p.rest.binding);
                }
                try self.emitOp(.pop);
            },
            .find => |*p| try self.compileFindPattern(pattern, p, fails),
            .alternative => |alt| {
                // Try the left side on a copy of the value; if it fails,
                // cut back to the value and try the right side on it.
                const mark_slot = try self.hiddenSlot(pattern, "alt-mark");
                try self.emitLocal(.mark_stack, mark_slot);
                try self.emitOp(.dup);
                var left_fails: std.ArrayListUnmanaged(usize) = .empty;
                defer left_fails.deinit(self.allocator);
                try self.compilePattern(alt.left, &left_fails);
                try self.emitOp(.pop);
                const done = try self.emitJump(.jump);
                for (left_fails.items) |offset| try self.patchJump(offset);
                try self.emitLocal(.reset_stack, mark_slot);
                try self.compilePattern(alt.right, fails);
                try self.patchJump(done);
            },
            .unsupported => return error.UnsupportedNode,
        }
    }

    /// `[*pre, a, b, *post]`: tries each window of the deconstructed Array
    /// in turn, from the left. The Array and the window's start wait in
    /// hidden locals; a failed test inside a window cuts the stack back
    /// and moves the window one to the right.
    fn compileFindPattern(self: *Compiler, pattern: *const ast.Pattern, p: anytype, fails: *std.ArrayListUnmanaged(usize)) CompileError!void {
        const list_slot = try self.hiddenSlot(pattern, "find-list");
        const index_slot = try self.hiddenSlot(pattern, "find-index");
        const mark_slot = try self.hiddenSlot(pattern, "find-mark");
        const width: i64 = @intCast(p.requireds.len);
        if (p.constant) |c| try self.compileConstantTest(c, fails);
        if (p.requireds.len > std.math.maxInt(u8)) return error.UnsupportedNode;
        try self.emitOp(.deconstruct);
        try self.emitMatchLength(p.requireds.len, true, false, fails);
        try self.emitLocal(.set_local, list_slot);
        try self.emitConstant(.{ .integer = 0 });
        try self.emitLocal(.set_local, index_slot);
        try self.emitLocal(.mark_stack, mark_slot);

        // while index <= size - width
        const loop_start = self.chunk.code.items.len;
        try self.emitLocal(.push_local, index_slot);
        try self.emitLocal(.push_local, list_slot);
        try self.emitCallMethod("size", 0);
        try self.emitConstant(.{ .integer = width });
        try self.emitOp(.sub);
        try self.emitOp(.gt);
        try fails.append(self.allocator, try self.emitJump(.jump_if_true));

        var window_fails: std.ArrayListUnmanaged(usize) = .empty;
        defer window_fails.deinit(self.allocator);
        for (p.requireds, 0..) |*element, j| {
            try self.emitLocal(.push_local, list_slot);
            try self.emitLocal(.push_local, index_slot);
            try self.emitConstant(.{ .integer = @intCast(j) });
            try self.emitOp(.add);
            try self.emitCallMethod("[]", 1);
            try self.compilePattern(element, &window_fails);
        }
        if (p.left) |name| {
            // list[0 ... index]: drop `size - index` from the end.
            try self.emitLocal(.push_local, list_slot);
            try self.emitConstant(.{ .integer = 0 });
            try self.emitLocal(.push_local, list_slot);
            try self.emitCallMethod("size", 0);
            try self.emitLocal(.push_local, index_slot);
            try self.emitOp(.sub);
            try self.emitOp(.slice_array);
            try self.emitStoreName(name);
        }
        if (p.right) |name| {
            try self.emitLocal(.push_local, list_slot);
            try self.emitLocal(.push_local, index_slot);
            try self.emitConstant(.{ .integer = width });
            try self.emitOp(.add);
            try self.emitConstant(.{ .integer = 0 });
            try self.emitOp(.slice_array);
            try self.emitStoreName(name);
        }
        const done = try self.emitJump(.jump);

        for (window_fails.items) |offset| try self.patchJump(offset);
        try self.emitLocal(.reset_stack, mark_slot);
        try self.emitLocal(.push_local, index_slot);
        try self.emitConstant(.{ .integer = 1 });
        try self.emitOp(.add);
        try self.emitLocal(.set_local, index_slot);
        try self.emitJumpTo(loop_start);
        try self.patchJump(done);
    }

    /// Pops the value on top of the stack and fails unless
    /// `expr === value`: a value pattern.
    fn compilePatternTest(self: *Compiler, expr: ast.Node, fails: *std.ArrayListUnmanaged(usize)) CompileError!void {
        try self.compileNode(expr);
        try self.emitOp(.swap);
        try self.emitCallMethod("===", 1);
        try fails.append(self.allocator, try self.emitJump(.jump_if_false));
    }

    /// Fails unless `constant === value` for the value on top of the
    /// stack, which stays there: the `Const` of `Const(...)`/`Const[...]`.
    fn compileConstantTest(self: *Compiler, constant: ast.Node, fails: *std.ArrayListUnmanaged(usize)) CompileError!void {
        try self.emitOp(.dup);
        try self.compilePatternTest(constant, fails);
    }

    /// `match_length count flags; jump_if_false` to a failure.
    fn emitMatchLength(self: *Compiler, count: usize, at_least: bool, is_hash: bool, fails: *std.ArrayListUnmanaged(usize)) CompileError!void {
        try self.emitOp(.match_length);
        try self.emitU16(@intCast(count));
        try self.emitByte(@as(u8, @intFromBool(at_least)) | (@as(u8, @intFromBool(is_hash)) << 1));
        try fails.append(self.allocator, try self.emitJump(.jump_if_false));
    }

    /// Pushes an Array of a hash pattern's keys.
    fn emitPatternKeys(self: *Compiler, entries: []const ast.HashPatternEntry) CompileError!void {
        for (entries) |entry| try self.compileNode(entry.key);
        try self.emitBuildArray(entries.len);
    }

    /// Pops the value on top of the stack into the variable `name`,
    /// declaring it in the current scope unless an enclosing one has it.
    fn emitStoreName(self: *Compiler, name: []const u8) CompileError!void {
        const ref = try self.resolveVar(name) orelse VarRef{ .depth = 0, .slot = try self.declareLocal(name) };
        try self.emitStore(ref);
    }

    /// Pops the value on top of the stack and assigns its parts to `n`'s
    /// targets (see `ast.MultiWriteNode`), with `destructure`.
    fn compileDestructure(self: *Compiler, n: *ast.MultiWriteNode) CompileError!void {
        if (n.lefts.len > std.math.maxInt(u8) or n.rights.len > std.math.maxInt(u8)) return error.UnsupportedNode;
        try self.emitOp(.destructure);
        try self.emitByte(@intCast(n.lefts.len));
        try self.emitByte(@intFromBool(n.has_rest));
        try self.emitByte(@intCast(n.rights.len));
        for (n.lefts) |t| try self.emitAssignTarget(t);
        if (n.has_rest) {
            if (n.rest) |t| try self.emitAssignTarget(t) else try self.emitOp(.pop);
        }
        for (n.rights) |t| try self.emitAssignTarget(t);
    }

    /// Pops the value on top of the stack into a multiple or compound
    /// assignment's target (see `ast.MultiWriteNode`).
    fn emitAssignTarget(self: *Compiler, target: ast.Node) CompileError!void {
        switch (target) {
            .local_variable_read => |t| try self.emitStoreName(t.name),
            .instance_variable_read => |t| try self.emitNamed(.set_ivar, t.name),
            .global_variable_read => |t| try self.emitNamed(.set_global, t.name),
            .class_variable_read => |t| try self.emitNamed(.set_class_var, t.name),
            .multi_write => |t| try self.compileDestructure(t),
            // `recv.name = v` / `recv[args] = v`: slide the receiver and
            // each argument under the value, then call the setter.
            .call => |t| {
                if (t.args.len >= std.math.maxInt(u8)) return error.UnsupportedNode;
                try self.compileNode(t.receiver orelse return error.UnsupportedNode);
                try self.emitOp(.swap);
                for (t.args) |arg| {
                    try self.compileNode(arg);
                    try self.emitOp(.swap);
                }
                try self.emitCallMethod(try self.setterName(t.method), @intCast(t.args.len + 1));
                try self.emitOp(.pop);
            },
            else => return error.UnsupportedNode,
        }
    }

    /// `name=`, the setter a call target is assigned through.
    fn setterName(self: *Compiler, name: []const u8) CompileError![]const u8 {
        return std.fmt.allocPrint(self.names.allocator(), "{s}=", .{name});
    }

    /// Compiles `target op= value`, `||=` and `&&=` (see
    /// `ast.OpAssignNode`). A variable target is read, combined and
    /// written in place. A call target's receiver and arguments go to
    /// hidden locals first, so they're evaluated once for both the read
    /// (`recv[args]` / `recv.name`) and the write (`[]=` / `name=`):
    ///
    /// ```
    ///     <recv>; set_local recv; <arg i>; set_local arg_i ...
    ///     push_local recv; push_local arg_i ...; call_method name argc
    ///     dup; jump_if_true end; pop        ; `||=` (`&&=`: jump_if_false)
    ///     <value> [; op]                    ; `op=`: combined with the current value
    ///     set_local new
    ///     push_local recv; push_local arg_i ...; push_local new
    ///     call_method name= argc+1; pop
    ///     push_local new
    /// end:
    /// ```
    fn compileOpAssign(self: *Compiler, n: *ast.OpAssignNode) CompileError!void {
        var call_slots: ?struct { recv: u16, new: u16, args: [op_assign_arg_tags.len]u16 } = null;
        switch (n.target) {
            .local_variable_read => |t| {
                // An unassigned local reads as nil (`x ||= 1`): its slot was
                // reserved, so declare it here if no write came first.
                const ref = try self.resolveVar(t.name) orelse VarRef{ .depth = 0, .slot = try self.declareLocal(t.name) };
                if (ref.depth == 0) {
                    try self.emitLocal(.push_local, ref.slot);
                } else {
                    try self.emitOp(.push_upvalue);
                    try self.emitByte(ref.depth);
                    try self.emitU16(ref.slot);
                }
            },
            .instance_variable_read, .global_variable_read => try self.compileNode(n.target),
            .call => |t| {
                if (t.args.len > op_assign_arg_tags.len) return error.UnsupportedNode;
                var slots: @TypeOf(call_slots.?) = .{ .recv = try self.hiddenSlot(n, "recv"), .new = try self.hiddenSlot(n, "new"), .args = undefined };
                try self.compileNode(t.receiver orelse return error.UnsupportedNode);
                try self.emitLocal(.set_local, slots.recv);
                for (t.args, 0..) |arg, i| {
                    slots.args[i] = try self.hiddenSlot(n, op_assign_arg_tags[i]);
                    try self.compileNode(arg);
                    try self.emitLocal(.set_local, slots.args[i]);
                }
                try self.emitLocal(.push_local, slots.recv);
                for (slots.args[0..t.args.len]) |slot| try self.emitLocal(.push_local, slot);
                try self.emitCallMethod(t.method, @intCast(t.args.len));
                call_slots = slots;
            },
            else => return error.UnsupportedNode,
        }

        var end_jump: ?usize = null;
        switch (n.op) {
            .or_, .and_ => {
                try self.emitOp(.dup);
                end_jump = try self.emitJump(if (n.op == .or_) .jump_if_true else .jump_if_false);
                try self.emitOp(.pop);
                try self.compileNode(n.value);
            },
            .binary => |op| {
                try self.compileNode(n.value);
                try self.emitOp(binOpCode(op));
            },
            .method => |m| {
                try self.compileNode(n.value);
                try self.emitCallMethod(m, 1);
            },
        }

        if (call_slots) |slots| {
            const t = n.target.call;
            try self.emitLocal(.set_local, slots.new);
            try self.emitLocal(.push_local, slots.recv);
            for (slots.args[0..t.args.len]) |slot| try self.emitLocal(.push_local, slot);
            try self.emitLocal(.push_local, slots.new);
            try self.emitCallMethod(try self.setterName(t.method), @intCast(t.args.len + 1));
            try self.emitOp(.pop);
            try self.emitLocal(.push_local, slots.new);
        } else {
            try self.emitOp(.dup);
            try self.emitAssignTarget(n.target);
        }
        if (end_jump) |offset| try self.patchJump(offset);
    }
};

/// The value of an expression built only from Integer literals and
/// `+`, `-`, `*`, if it fits an i64. Overflow (which promotes to a bignum)
/// is left to the VM, and so is division, which can raise.
fn foldInt(node: ast.Node) ?i64 {
    switch (node) {
        .integer_literal => |n| return n.value,
        .binary => |n| {
            const a = foldInt(n.left) orelse return null;
            const b = foldInt(n.right) orelse return null;
            const r, const o = switch (n.op) {
                .add => @addWithOverflow(a, b),
                .sub => @subWithOverflow(a, b),
                .mul => @mulWithOverflow(a, b),
                else => return null,
            };
            return if (o == 0) r else null;
        },
        else => return null,
    }
}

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
        @intFromEnum(OpCode.push_const), 0x00, 0x00, 0x00, 0x00,
    }, c.chunk.code.items);
    try testing.expectEqual(@as(usize, 1), c.chunk.constants.count());
    try testing.expectEqual(@as(i64, 42), c.chunk.constants.get(0).integer);
}

test "acceptance: \"1 + 2\" compiles to the folded constant 3" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const expr = ast.makeBinary(arena, .add, ast.makeInteger(arena, 1), ast.makeInteger(arena, 2));
    try c.compileProgram(expr);

    // Integer-literal arithmetic is folded: one constant, 3.
    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_const), 0x00, 0x00, 0x00, 0x00,
    }, c.chunk.code.items);
    try testing.expectEqual(@as(usize, 1), c.chunk.constants.count());
    try testing.expectEqual(@as(i64, 3), c.chunk.constants.get(0).integer);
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
        @intFromEnum(OpCode.push_true),  @intFromEnum(OpCode.pop),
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

    // The local's slot is reserved up front, then the write's value is
    // stored into it and the statement's leftover copy popped.
    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_nil),
        @intFromEnum(OpCode.push_const),
        0x00,
        0x00,
        0x00,
        0x00,
        @intFromEnum(OpCode.dup),
        @intFromEnum(OpCode.set_local),
        0x00,
        0x00,
        @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_local),
        0x00,
        0x00,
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
        @intFromEnum(OpCode.push_const),
        0x00,
        0x00,
        0x00,
        0x00,
        @intFromEnum(OpCode.call_method),
        0x00,
        0x00,
        0x00,
        0x01,
        0x01 | instructions.IMPLICIT_SELF,
    }, c.chunk.code.items);
    try testing.expectEqualStrings("puts", c.chunk.constants.get(1).symbol);
}

test "a call whose block is not a block literal (e.g. `&blk`) is unsupported" {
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

fn readTarget(code: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, code[at..][0..4], .big);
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
    const else_target = readTarget(code, 2);
    try testing.expectEqual(@intFromEnum(OpCode.push_const), code[6]);
    try testing.expectEqual(@intFromEnum(OpCode.jump), code[11]);
    const end_target = readTarget(code, 12);
    try testing.expectEqual(@as(usize, else_target), 16);
    try testing.expectEqual(@intFromEnum(OpCode.push_const), code[16]);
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
    // The loop's hidden stack-mark local is reserved, then marked on entry.
    try testing.expectEqualSlices(u8, &.{ @intFromEnum(OpCode.push_nil), @intFromEnum(OpCode.mark_stack), 0, 0 }, code[0..4]);
    // loop_start (4): push_false; jump_if_false -> end
    try testing.expectEqual(@intFromEnum(OpCode.push_false), code[4]);
    try testing.expectEqual(@intFromEnum(OpCode.jump_if_false), code[5]);
    // body: push_const 0; pop; jump loop_start
    try testing.expectEqual(@intFromEnum(OpCode.push_const), code[10]);
    try testing.expectEqual(@intFromEnum(OpCode.pop), code[15]);
    try testing.expectEqual(@intFromEnum(OpCode.jump), code[16]);
    const back_target = readTarget(code, 17);
    try testing.expectEqual(@as(usize, 4), back_target);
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

    // Integer-literal arithmetic is folded: one constant, 3.
    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_const), 0x00, 0x00, 0x00, 0x00,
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
            .div, // not folded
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
        @intFromEnum(OpCode.push_const), 0, 0, 0, 0,
        @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_const), 0, 0, 0, 0,
        @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_const), 0, 0, 0, 1,
        @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_const), 0, 0, 0, 2,
    }, code);
}

/// Whether `op` occurs as an instruction (not an operand byte) in `code`.
fn containsOp(code: []const u8, op: OpCode) bool {
    var i: usize = 0;
    while (i < code.len) {
        const here: OpCode = @enumFromInt(code[i]);
        if (here == op) return true;
        i += 1;
        for (instructions.operands(here)) |kind| i += switch (kind) {
            .u8 => 1,
            .u16 => 2,
            .u32, .pool => 4,
        };
    }
    return false;
}

test "ivar write compiles to push_const, dup, set_ivar; read to get_ivar" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const statements = arena.alloc(ast.Node, 3);
    statements[0] = ast.makeInstanceVarWrite(arena, "@x", ast.makeInteger(arena, 1));
    statements[1] = ast.makeInstanceVarRead(arena, "@x");
    statements[2] = ast.makeSelf(arena);
    try c.compileProgram(ast.makeProgram(arena, statements));

    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_const), 0, 0, 0, 0,
        @intFromEnum(OpCode.dup),
        @intFromEnum(OpCode.set_ivar),   0, 0, 0, 1,
        @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.get_ivar),   0, 0, 0, 1,
        @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_self),
    }, c.chunk.code.items);
    try testing.expectEqualStrings("@x", c.chunk.constants.get(1).symbol);
}

test "global write compiles to push_const, dup, set_global; read to push_global" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const statements = arena.alloc(ast.Node, 2);
    statements[0] = ast.makeGlobalVarWrite(arena, "$x", ast.makeInteger(arena, 1));
    statements[1] = ast.makeGlobalVarRead(arena, "$x");
    try c.compileProgram(ast.makeProgram(arena, statements));

    try testing.expectEqualSlices(u8, &.{
        @intFromEnum(OpCode.push_const), 0, 0, 0, 0,
        @intFromEnum(OpCode.dup),
        @intFromEnum(OpCode.set_global), 0, 0, 0, 1,
        @intFromEnum(OpCode.pop),
        @intFromEnum(OpCode.push_global), 0, 0, 0, 1,
    }, c.chunk.code.items);
    try testing.expectEqualStrings("$x", c.chunk.constants.get(1).symbol);
}

test "class Foo < Bar: superclass, define_class, jumped-over body, exec_class_body" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const def = ast.makeDef(arena, "answer", &.{}, ast.makeInteger(arena, 42));
    const class_node = ast.makeClassDef(arena, "Foo", ast.makeConstantRead(arena, "Bar"), def);
    try c.compileProgram(class_node);

    const code = c.chunk.code.items;
    const name = c.chunk.constants.get(0).symbol; // interned before the superclass
    try testing.expectEqualStrings("Foo", name);
    try testing.expectEqual(@intFromEnum(OpCode.push_constant), code[0]);
    try testing.expectEqual(@intFromEnum(OpCode.define_class), code[5]);
    try testing.expectEqual(@as(u8, 1), code[10]); // has_superclass
    try testing.expectEqual(@intFromEnum(OpCode.jump), code[11]);
    const after_body = readTarget(code, 12);

    // The class body holds the method's own jumped-over body, then
    // installs it with define_method (not a top-level function).
    try testing.expectEqual(@intFromEnum(OpCode.jump), code[16]);
    try testing.expect(containsOp(code[16..after_body], .define_method));
    try testing.expectEqual(@intFromEnum(OpCode.return_op), code[after_body - 1]);

    try testing.expectEqual(@intFromEnum(OpCode.exec_class_body), code[after_body]);
    try testing.expectEqual(after_body + 5, code.len);
    const body_idx = std.mem.readInt(u32, code[after_body + 1 ..][0..4], .big);
    try testing.expectEqualStrings("Foo", c.chunk.constants.get(body_idx).function.name);
    try testing.expectEqual(@as(?usize, 16), c.chunk.constants.get(body_idx).function.bytecode_start);
}

test "a top-level def is installed with define_method and still callable directly" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    try c.compileProgram(ast.makeDef(arena, "f", &.{}, ast.makeInteger(arena, 1)));
    const code = c.chunk.code.items;
    // jump; push_const 1; return_op; define_method func_idx, 0; push_const :f
    try testing.expectEqual(@intFromEnum(OpCode.define_method), code[11]);
    const func_idx = std.mem.readInt(u32, code[12..16], .big);
    try testing.expectEqualStrings("f", c.chunk.constants.get(func_idx).function.name);
    try testing.expectEqual(@as(u8, 0), code[16]);
}

test "def, class and module are rejected inside a def body" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    const inner_def = ast.makeDef(arena, "inner", &.{}, ast.makeNil(arena));
    const inner_class = ast.makeClassDef(arena, "Inner", null, ast.makeNil(arena));
    const inner_module = ast.makeModuleDef(arena, "Inner", ast.makeNil(arena));
    for ([_]ast.Node{ inner_def, inner_class, inner_module }) |inner| {
        var c = Compiler.init(gpa);
        defer c.deinit();
        try testing.expectError(error.UnsupportedNode, c.compileProgram(ast.makeDef(arena, "outer", &.{}, inner)));
    }
}

test "inside a class, a bare call goes through call_method even if a top-level def has that name" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    const statements = arena.alloc(ast.Node, 2);
    statements[0] = ast.makeDef(arena, "helper", &.{}, ast.makeInteger(arena, 1));
    const call = ast.makeCall(arena, null, "helper", &.{}, null);
    statements[1] = ast.makeClassDef(arena, "Foo", null, ast.makeDef(arena, "m", &.{}, call));
    try c.compileProgram(ast.makeProgram(arena, statements));

    // The only `call` opcode would come from the top-level shortcut.
    const code = c.chunk.code.items;
    try testing.expect(!containsOp(code, .call));
    try testing.expect(containsOp(code, .call_method));
}

/// Parses `source` through Prism and the translator, then compiles it into
/// `c`. `fola_ast` must outlive `c`'s use of the AST (block params point
/// into it).
fn compileSource(gpa: std.mem.Allocator, fola_ast: *ast.Ast, c: *Compiler, source: [:0]const u8) !void {
    const prism = @import("prism.zig");
    const translator = @import("translator.zig");
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, fola_ast, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    try c.compileProgram(node);
}

/// The `(argc, flags)` operands of every `invoke_super` in `code`, in order.
fn superOperands(gpa: std.mem.Allocator, code: []const u8) ![][2]u8 {
    var found: std.ArrayListUnmanaged([2]u8) = .empty;
    errdefer found.deinit(gpa);
    var i: usize = 0;
    while (i < code.len) {
        const here: OpCode = @enumFromInt(code[i]);
        if (here == .invoke_super) try found.append(gpa, .{ code[i + 1], code[i + 2] });
        i += 1;
        for (instructions.operands(here)) |kind| i += switch (kind) {
            .u8 => 1,
            .u16 => 2,
            .u32, .pool => 4,
        };
    }
    return found.toOwnedSlice(gpa);
}

test "super compiles to invoke_super with its argc and block/forward flags" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c,
        \\class A < B
        \\  def f(x)
        \\    super
        \\    super()
        \\    super(x, 1)
        \\    super { 1 }
        \\  end
        \\end
    );
    const ops = try superOperands(gpa, c.chunk.code.items);
    defer gpa.free(ops);
    const F = instructions.SUPER_FORWARD;
    const B = instructions.SUPER_HAS_BLOCK;
    try testing.expectEqualSlices([2]u8, &.{ .{ 0, F }, .{ 0, 0 }, .{ 2, 0 }, .{ 0, F | B } }, ops);
}

test "super outside a def is rejected" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try testing.expectError(error.UnsupportedNode, compileSource(gpa, &fola_ast, &c, "super\n"));
}

test "a block compiles to a closure constant passed with call_method_block, reaching outer locals as upvalues" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "total = 0\nself.each { |x| total = total + x }\n");

    const code = c.chunk.code.items;
    try testing.expect(containsOp(code, .call_method_block));
    try testing.expect(containsOp(code, .push_upvalue));
    try testing.expect(containsOp(code, .set_upvalue));
    try testing.expect(containsOp(code, .return_block));
    try testing.expect(!containsOp(code, .call_method));
    var closures: usize = 0;
    for (c.chunk.constants.items.items) |v| {
        if (v == .closure) closures += 1;
    }
    try testing.expectEqual(@as(usize, 1), closures);
}

test "a bare call to a top-level def with a block is an implicit-self call_method_block" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "def f\n  yield 1\nend\nf { |x| x }\n");

    const code = c.chunk.code.items;
    try testing.expect(containsOp(code, .yield_op));
    try testing.expect(containsOp(code, .call_method_block));
    try testing.expect(!containsOp(code, .call));
    // The program ends with `call_method_block name 0|implicit`.
    try testing.expectEqual(@intFromEnum(OpCode.call_method_block), code[code.len - 6]);
    try testing.expectEqual(instructions.IMPLICIT_SELF, code[code.len - 1]);
}

test "begin/rescue/ensure lowers to catch-all handlers and match_exception" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c,
        \\begin
        \\  raise "x"
        \\rescue ArgumentError => e
        \\  retry
        \\ensure
        \\  1
        \\end
        \\
    );

    const code = c.chunk.code.items;
    // Locals (`e`) are reserved up front, then the ensure handler opens.
    try testing.expectEqual(@intFromEnum(OpCode.push_nil), code[0]);
    try testing.expectEqual(@intFromEnum(OpCode.push_handler), code[1]);
    try testing.expectEqual(instructions.CATCH_ALL_CLASS, std.mem.readInt(u32, code[2..6], .big));
    // The rescue handler follows; `retry` jumps back to it.
    try testing.expectEqual(@intFromEnum(OpCode.push_handler), code[10]);
    try testing.expect(containsOp(code, .build_exception));
    try testing.expect(containsOp(code, .match_exception));
    try testing.expect(containsOp(code, .pop_handler));
    var i: usize = 0;
    var retry_jump_found = false;
    while (i < code.len) {
        const op: OpCode = @enumFromInt(code[i]);
        if (op == .jump and readTarget(code, i + 1) == 10) retry_jump_found = true;
        i += 1;
        for (instructions.operands(op)) |kind| i += switch (kind) {
            .u8 => 1,
            .u16 => 2,
            .u32, .pool => 4,
        };
    }
    try testing.expect(retry_jump_found);
}

test "Integer-literal arithmetic is folded at compile time" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "60 * 60 + 1\n");
    const code = c.chunk.code.items;
    try testing.expectEqual(@as(usize, 0), countOp(code, .mul));
    try testing.expectEqual(@as(usize, 0), countOp(code, .add));
    try testing.expectEqual(@as(usize, 1), countOp(code, .push_const));
}

test "Integer-literal arithmetic that overflows is not folded" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "3037000500 * 3037000500\n");
    const code = c.chunk.code.items;
    try testing.expectEqual(@as(usize, 1), countOp(code, .mul));
}

test "statements after a return are not compiled" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "def f(a)\n  return a\n  a + 1\nend\n");
    try testing.expectEqual(@as(usize, 0), countOp(c.chunk.code.items, .add));
}

test "retry outside a rescue clause is unsupported" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try testing.expectError(error.UnsupportedNode, compileSource(gpa, &fola_ast, &c, "begin\n  retry\nensure\n  1\nend\n"));
}

test "a def with a default opens with jump_if_arg_given over the default's code" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "def f(a, b = 7, *r, k:, **o, &blk)\n  b\nend\n");

    // jump over the body; then the prologue for `b` (param 1):
    // jump_if_arg_given 1, after; push_const 7; set_local 1; after: ...
    const code = c.chunk.code.items;
    try testing.expectEqual(@intFromEnum(OpCode.jump_if_arg_given), code[5]);
    try testing.expectEqual(@as(u8, 1), code[6]);
    const after = readTarget(code, 7);
    try testing.expectEqual(@intFromEnum(OpCode.push_const), code[11]);
    try testing.expectEqualSlices(u8, &.{ @intFromEnum(OpCode.set_local), 0, 1 }, code[16..19]);
    try testing.expectEqual(@as(u32, 19), after);
    // The body reads `b` from slot 1; params fill slots 0..5.
    try testing.expectEqualSlices(u8, &.{ @intFromEnum(OpCode.push_local), 0, 1, @intFromEnum(OpCode.return_op) }, code[19..23]);
    try testing.expectEqual(@as(usize, 1), countOp(code, .jump_if_arg_given));
}

test "return inside begin/ensure pops the handlers it leaves and runs the ensure code" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c,
        \\def f
        \\  begin
        \\    begin
        \\      return 1
        \\    rescue
        \\      2
        \\    end
        \\  ensure
        \\    :done
        \\  end
        \\end
        \\
    );
    const code = c.chunk.code.items;
    // Two `return_op`s: the `return` and the body's own.
    try testing.expectEqual(@as(usize, 2), countOp(code, .return_op));
    // pop_handler: the return pops the rescue's and the ensure's; the
    // normal paths pop each once more.
    try testing.expectEqual(@as(usize, 4), countOp(code, .pop_handler));
    // The ensure code (`push_const :done`) is emitted three times: on the
    // return path, the normal path and the exceptional path.
    var done_idx: ?u32 = null;
    for (c.chunk.constants.items.items, 0..) |v, idx| {
        if (v == .symbol and std.mem.eql(u8, v.symbol, "done")) done_idx = @intCast(idx);
    }
    var push_done: [5]u8 = undefined;
    push_done[0] = @intFromEnum(OpCode.push_const);
    std.mem.writeInt(u32, push_done[1..5], done_idx.?, .big);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, code, &push_done));
}

test "def self. compiles at the top level, and every parameter kind is accepted" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "def self.f(a, o = 1, *r, z, k:, j: 2, **opts, &b)\n  a\nend\nf(1, 2, k: 3)\n");
    try testing.expect(containsOp(c.chunk.code.items, .build_hash));
}

test "an array literal with splats builds its plain runs and spreads each splat in" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();
    // `[1, *a, 2, 3, *b]` with `a`/`b` as nil literals.
    const elements = arena.alloc(ast.Node, 5);
    elements[0] = ast.makeInteger(arena, 1);
    elements[1] = ast.makeSplat(arena, ast.makeNil(arena));
    elements[2] = ast.makeInteger(arena, 2);
    elements[3] = ast.makeInteger(arena, 3);
    elements[4] = ast.makeSplat(arena, ast.makeNil(arena));
    try c.compileProgram(ast.makeNode(arena, ast.ArrayLiteralNode{ .loc = ast.Location.none(), .elements = elements }));

    const B = @intFromEnum(OpCode.build_array);
    const S = @intFromEnum(OpCode.append_splat);
    const C = @intFromEnum(OpCode.push_const);
    const N = @intFromEnum(OpCode.push_nil);
    try testing.expectEqualSlices(u8, &.{
        C, 0, 0, 0, 0, B, 0, 1, // [1]
        N, S, // *nil
        C, 0, 0, 0, 1, C, 0, 0, 0, 2, B, 0, 2, S, // 2, 3
        N, S, // *nil
    }, c.chunk.code.items);
}

test "a leading splat starts from an empty array; no splat is a single build_array" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    const elements = arena.alloc(ast.Node, 1);
    elements[0] = ast.makeSplat(arena, ast.makeNil(arena));
    var c = Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(ast.makeNode(arena, ast.ArrayLiteralNode{ .loc = ast.Location.none(), .elements = elements }));
    const B = @intFromEnum(OpCode.build_array);
    try testing.expectEqualSlices(u8, &.{ B, 0, 0, @intFromEnum(OpCode.push_nil), @intFromEnum(OpCode.append_splat) }, c.chunk.code.items);

    var plain = Compiler.init(gpa);
    defer plain.deinit();
    try plain.compileProgram(ast.makeNode(arena, ast.ArrayLiteralNode{ .loc = ast.Location.none(), .elements = &.{} }));
    try testing.expectEqualSlices(u8, &.{ B, 0, 0 }, plain.chunk.code.items);
}

test "ranges compile to build_range with an exclusive flag; an index node to call_method []" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    const statements = arena.alloc(ast.Node, 3);
    statements[0] = ast.makeRange(arena, ast.makeInteger(arena, 1), ast.makeInteger(arena, 2), true);
    statements[1] = ast.makeRange(arena, ast.makeInteger(arena, 1), ast.makeInteger(arena, 2), false);
    statements[2] = ast.makeIndex(arena, ast.makeNil(arena), ast.makeInteger(arena, 0));
    var c = Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(ast.makeProgram(arena, statements));

    const code = c.chunk.code.items;
    const R = @intFromEnum(OpCode.build_range);
    try testing.expect(std.mem.indexOf(u8, code, &.{ R, 0 }) != null);
    try testing.expect(std.mem.indexOf(u8, code, &.{ R, 1 }) != null);
    try testing.expectEqual(@as(usize, 1), countOp(code, .call_method));
    const name_idx = std.mem.readInt(u32, code[code.len - 5 ..][0..4], .big);
    try testing.expectEqualStrings("[]", c.chunk.constants.get(name_idx).symbol);
}

/// How many times `op` occurs as an instruction in `code`.
fn countOp(code: []const u8, op: OpCode) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < code.len) {
        const here: OpCode = @enumFromInt(code[i]);
        if (here == op) n += 1;
        i += 1;
        for (instructions.operands(here)) |kind| i += switch (kind) {
            .u8 => 1,
            .u16 => 2,
            .u32, .pool => 4,
        };
    }
    return n;
}

test "constants and class variables compile to their own opcodes; Foo::Bar to push_scoped_constant" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "MAX = 1\nMAX\nM::X\nclass C\n  @@n = 1\n  @@n\nend\n");

    const code = c.chunk.code.items;
    try testing.expectEqual(@as(usize, 1), countOp(code, .set_constant));
    try testing.expectEqual(@as(usize, 2), countOp(code, .push_constant)); // `MAX` and `M`
    try testing.expectEqual(@as(usize, 1), countOp(code, .push_scoped_constant));
    try testing.expectEqual(@as(usize, 1), countOp(code, .set_class_var));
    try testing.expectEqual(@as(usize, 1), countOp(code, .push_class_var));
    try testing.expectEqual(@as(usize, 0), countOp(code, .call_method));
    // The assignments leave their value as the expression's value.
    const S = @intFromEnum(OpCode.set_constant);
    try testing.expect(std.mem.indexOf(u8, code, &.{ @intFromEnum(OpCode.dup), S }) != null);
}

test "&& and || compile to dup and a conditional jump over the right side; ~ to bit_not" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "1 && 2\n");
    const D = @intFromEnum(OpCode.dup);
    const P = @intFromEnum(OpCode.pop);
    const C = @intFromEnum(OpCode.push_const);
    // push_const 1; dup; jump_if_false end; pop; push_const 2; end:
    try testing.expectEqualSlices(u8, &.{ C, 0, 0, 0, 0, D, @intFromEnum(OpCode.jump_if_false), 0, 0, 0, 17, P, C, 0, 0, 0, 1 }, c.chunk.code.items);

    var o = Compiler.init(gpa);
    defer o.deinit();
    try compileSource(gpa, &fola_ast, &o, "nil || ~5\n");
    try testing.expect(containsOp(o.chunk.code.items, .jump_if_true));
    try testing.expectEqual(@intFromEnum(OpCode.bit_not), o.chunk.code.items[o.chunk.code.items.len - 1]);
}

test "case/when keeps its subject in a hidden local and tests each condition with ===" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "case 5\nwhen 1, 2 then :a\nwhen Integer then :b\nelse :c\nend\n");
    const code = c.chunk.code.items;
    // One reserved hidden local (slot 0), set once, read per condition.
    try testing.expectEqual(@intFromEnum(OpCode.push_nil), code[0]);
    try testing.expectEqual(@as(usize, 1), countOp(code, .set_local));
    try testing.expectEqual(@as(usize, 3), countOp(code, .push_local));
    try testing.expectEqual(@as(usize, 3), countOp(code, .call_method));
    try testing.expectEqual(@as(usize, 3), countOp(code, .jump_if_true));
}

test "loops mark the stack; break and next reset it and jump" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "i = 0\nwhile true\n  i += 1\n  next if i == 1\n  break i\nend\nfor x in [1] do redo if false end\n");
    const code = c.chunk.code.items;
    try testing.expectEqual(@as(usize, 2), countOp(code, .mark_stack));
    try testing.expectEqual(@as(usize, 3), countOp(code, .reset_stack));
}

test "multiple assignment destructures into each target, keeping the value" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "a, *b, c = 1, 2, 3, 4\n");
    const code = c.chunk.code.items;
    const at = std.mem.indexOfScalar(u8, code, @intFromEnum(OpCode.destructure)).?;
    try testing.expectEqual(@intFromEnum(OpCode.dup), code[at - 1]);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1 }, code[at + 1 .. at + 4]);
    try testing.expectEqual(@as(usize, 3), countOp(code, .set_local));
}

test "redo in a block, and when *list, are unsupported" {
    const gpa = testing.allocator;
    for ([_][:0]const u8{ "[1].each { redo }\n", "case 1\nwhen *[1] then 2\nend\n" }) |source| {
        var fola_ast = ast.Ast.init(gpa);
        defer fola_ast.deinit();
        var c = Compiler.init(gpa);
        defer c.deinit();
        try testing.expectError(error.UnsupportedNode, compileSource(gpa, &fola_ast, &c, source));
    }
}

test "break in a block registers a BREAK_CLASS handler at the call and raises with break_block" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    var c = Compiler.init(gpa);
    defer c.deinit();
    try compileSource(gpa, &fola_ast, &c, "[1].each { break 5 }\n");
    const code = c.chunk.code.items;
    try testing.expectEqual(@intFromEnum(OpCode.push_handler), code[0]);
    try testing.expectEqual(instructions.BREAK_CLASS, std.mem.readInt(u32, code[1..5], .big));
    try testing.expect(containsOp(code, .break_block));
    try testing.expect(containsOp(code, .break_value));
}

test "Chunk line table: one entry per run of same-line code, looked up by offset" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try testing.expectEqual(@as(u32, 0), chunk.lineAt(0)); // no line info
    try chunk.markLine(gpa, 0, 1);
    try chunk.markLine(gpa, 3, 1); // same line: no new entry
    try chunk.markLine(gpa, 5, 4);
    try chunk.markLine(gpa, 5, 2); // nothing emitted for line 4: replaced
    try chunk.markLine(gpa, 9, 7);
    try chunk.markLine(gpa, 9, 2); // ... and merged back into line 2's run
    try chunk.markLine(gpa, 12, 3);

    try testing.expectEqualSlices(Chunk.LineStart, &.{
        .{ .offset = 0, .line = 1 },
        .{ .offset = 5, .line = 2 },
        .{ .offset = 12, .line = 3 },
    }, chunk.lines.items);
    for ([_][2]u32{ .{ 0, 1 }, .{ 4, 1 }, .{ 5, 2 }, .{ 11, 2 }, .{ 12, 3 }, .{ 99, 3 } }) |case| {
        try testing.expectEqual(case[1], chunk.lineAt(case[0]));
    }
}

test "compiling records each node's line; a node without a location keeps its parent's" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = Compiler.init(gpa);
    defer c.deinit();

    // `1 + 2` on line 3, its left operand on line 4, the right without a
    // location.
    const left = ast.makeInteger(arena, 1);
    left.integer_literal.loc.line = 4;
    const expr = ast.makeBinary(arena, .div, left, ast.makeInteger(arena, 2));
    expr.binary.loc.line = 3;
    try c.compileProgram(expr);

    // push_const 1 (4), push_const 2 (3), add (3).
    try testing.expectEqual(@as(u32, 4), c.chunk.lineAt(0));
    try testing.expectEqual(@as(u32, 3), c.chunk.lineAt(5));
    try testing.expectEqual(@as(u32, 3), c.chunk.lineAt(10));
}
