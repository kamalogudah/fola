//! Environment/scope management for the tree-walking interpreter.
//!
//! An `Environment` holds variable bindings for a single lexical scope and
//! (optionally) points at the enclosing scope, forming a parent chain that
//! `get()` walks to resolve names declared in an outer scope.

const std = @import("std");
const profiler = @import("profiler.zig");
const ast = @import("ast");
const value = @import("value");
const time = @import("time.zig");
/// Sandbox and taint state, re-exported for code that holds an `Environment`.
pub const security = @import("security.zig");
const Value = value.Value;

/// A source file parsed for `require`/`load`. `root` borrows from state
/// behind `context` (the source text, parser arena, and AST arena), which
/// `release` frees; the root scope keeps every one alive until `deinit()`,
/// since methods and classes the file defines point into its AST.
pub const ParsedSource = struct {
    root: ast.Node,
    context: *anyopaque,
    release: *const fn (context: *anyopaque) void,
};

/// The outcome of `SourceParser`: the parsed file, or a `SyntaxError`
/// message (allocated with the allocator passed in).
pub const ParseResult = union(enum) {
    parsed: ParsedSource,
    syntax_error: []const u8,
};

/// Parses `source` (read from `path`) into an AST. Supplied by the
/// embedder, since the evaluator sits below the parser in the build graph.
pub const SourceParser = *const fn (allocator: std.mem.Allocator, path: []const u8, source: []const u8) error{OutOfMemory}!ParseResult;

/// `SourceParser` for code run in a scope that already has `locals`.
pub const LocalsParser = *const fn (allocator: std.mem.Allocator, path: []const u8, source: []const u8, locals: []const []const u8) error{OutOfMemory}!ParseResult;

/// A live source call. The evaluator links these on the host stack and removes
/// them as calls return; only copied location data may escape into Ruby values.
pub const CallFrame = struct {
    previous: ?*const CallFrame,
    path: []const u8,
    line: u32,
    label: []const u8,
};

/// A running `catch` block and its tag.
pub const CatchFrame = struct {
    previous: ?*const CatchFrame,
    tag: value.Value,
};

/// A scope's local variables, in definition order.
///
/// Most scopes (method calls and blocks) hold a handful of locals, so they're
/// kept in a flat list and found by a linear scan: for a few short names that
/// is cheaper than hashing the name on every read and write. The first
/// `inline_capacity` locals live inside the struct, so binding a call's
/// parameters doesn't allocate. A scope that grows past `index_threshold`
/// locals (e.g. a long top-level script) also gets a hash index.
pub const Locals = struct {
    const inline_capacity = 4;
    const index_threshold = 16;

    /// A local as `Iterator` yields it: pointers into the scope's slot.
    pub const Entry = struct {
        key_ptr: *[]const u8,
        value_ptr: *Value,
    };

    const Slot = struct {
        name: []const u8,
        value: Value,
    };

    inline_slots: [inline_capacity]Slot = undefined,
    heap_slots: std.ArrayList(Slot) = .empty,
    len: u32 = 0,
    index: std.StringHashMapUnmanaged(u32) = .empty,

    /// A scope with no locals.
    pub const empty: Locals = .{};

    fn slots(self: anytype) switch (@TypeOf(self)) {
        *Locals => []Slot,
        *const Locals => []const Slot,
        else => unreachable,
    } {
        return if (self.len <= inline_capacity) self.inline_slots[0..self.len] else self.heap_slots.items;
    }

    fn find(self: *const Locals, name: []const u8) ?u32 {
        if (self.len > index_threshold) return self.index.get(name);
        for (self.slots(), 0..) |slot, i| {
            if (slot.name.len == name.len and (slot.name.ptr == name.ptr or std.mem.eql(u8, slot.name, name))) return @intCast(i);
        }
        return null;
    }

    /// The value of local `name`, or null when it isn't defined in this scope.
    pub fn get(self: *const Locals, name: []const u8) ?Value {
        const i = self.find(name) orelse return null;
        return self.slots()[i].value;
    }

    /// The slot for `name`, valid until the next `put` of a new name.
    pub fn getPtr(self: *Locals, name: []const u8) ?*Value {
        const i = self.find(name) orelse return null;
        return &self.slots()[i].value;
    }

    /// Whether local `name` is defined in this scope.
    pub fn contains(self: *const Locals, name: []const u8) bool {
        return self.find(name) != null;
    }

    /// The number of locals.
    pub fn count(self: *const Locals) usize {
        return self.len;
    }

    /// Set local `name`, defining it at the end of the order if it is new. `name`
    /// is borrowed and must outlive the scope.
    pub fn put(self: *Locals, allocator: std.mem.Allocator, name: []const u8, val: Value) !void {
        if (self.getPtr(name)) |slot| {
            slot.* = val;
            return;
        }
        if (self.len < inline_capacity) {
            self.inline_slots[self.len] = .{ .name = name, .value = val };
        } else {
            if (self.len == inline_capacity) {
                try self.heap_slots.ensureTotalCapacity(allocator, inline_capacity * 2);
                self.heap_slots.appendSliceAssumeCapacity(&self.inline_slots);
            }
            try self.heap_slots.append(allocator, .{ .name = name, .value = val });
        }
        self.len += 1;
        if (self.len == index_threshold + 1) {
            for (self.heap_slots.items, 0..) |slot, i| try self.index.put(allocator, slot.name, @intCast(i));
        } else if (self.len > index_threshold + 1) {
            try self.index.put(allocator, name, self.len - 1);
        }
    }

    /// Free the overflow storage and index, leaving an empty scope.
    pub fn deinit(self: *Locals, allocator: std.mem.Allocator) void {
        self.heap_slots.deinit(allocator);
        self.index.deinit(allocator);
        self.* = .empty;
    }

    /// Walks the locals in definition order.
    pub const Iterator = struct {
        slots: []Slot,
        i: usize = 0,

        /// The next local, or null after the last.
        pub fn next(it: *Iterator) ?Entry {
            if (it.i >= it.slots.len) return null;
            const slot = &it.slots[it.i];
            it.i += 1;
            return .{ .key_ptr = &slot.name, .value_ptr = &slot.value };
        }
    };

    /// Walks the local names in definition order.
    pub const KeyIterator = struct {
        inner: Iterator,

        /// The next name, or null after the last.
        pub fn next(it: *KeyIterator) ?*[]const u8 {
            return if (it.inner.next()) |entry| entry.key_ptr else null;
        }
    };

    /// Visits locals in definition order. Adding a local invalidates it.
    pub fn iterator(self: *Locals) Iterator {
        return .{ .slots = self.slots() };
    }

    /// Iterate the local names in definition order.
    pub fn keyIterator(self: *Locals) KeyIterator {
        return .{ .inner = self.iterator() };
    }
};

/// What the tree-walker calls to run code the bytecode VM compiled. The
/// errors are the tree-walker's (`eval.EvalError`), which the VM's side
/// maps its own onto.
pub const VmBridge = struct {
    context: *anyopaque,
    call_closure: *const fn (context: *anyopaque, closure: *value.Closure, args: []const Value, self_value: ?Value) anyerror!Value,
    call_function: *const fn (context: *anyopaque, func: *value.UserFunction, args: []const Value, block: ?*value.Closure, self_value: ?Value) anyerror!Value,
};

/// A lexical scope: its locals, plus, on the root scope, the interpreter's
/// global state (classes, constants, globals, loaded files, sandbox and
/// security settings, threads). Child scopes reach that state through
/// `root()`.
pub const Environment = struct {
    spec_state: ?*@import("spec.zig").State = null,
    allocator: std.mem.Allocator,
    parent: ?*Environment,
    /// Sandbox mode, the filesystem jail, network allow list and `$SAFE`
    /// level, with the `Io` wrapper that enforces them (see `security.zig`).
    /// Only meaningful on the root scope, which must not move once a policy
    /// is active.
    security: security.State = .{},
    /// Set of tainted values (`Object#taint`, and everything read from
    /// outside the program: `ENV`, `ARGV`, files, sockets, `gets`), keyed
    /// like `frozen`; Strings by the address of their bytes, so a slice
    /// from the start of a tainted String is tainted too. Root scope only.
    tainted: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// User-defined global variables (`$name = value`). Root scope only.
    globals: std.StringHashMapUnmanaged(value.Value) = .empty,
    vars: Locals = .empty,
    functions: std.StringHashMapUnmanaged(*value.UserFunction) = .empty,
    /// Top-level constant bindings (e.g. `Point` → the class object created
    /// by `class Point`), resolved by walking up the parent chain.
    constants: std.StringHashMapUnmanaged(Value) = .empty,
    /// The receiver for `self` / implicit-ivar / implicit-method access in
    /// the current method call or class body. `null` at the top level.
    current_self: ?Value = null,
    /// Set while evaluating a class body so `def` statements register their
    /// methods on the class's method table instead of this scope.
    current_class: ?*value.Class = null,
    /// Owned runtime class objects. Freed (with their method tables) when
    /// this scope's `deinit()` runs.
    classes: std.ArrayList(*value.Class) = .empty,
    /// Owned runtime object instances (on the root scope; see
    /// `registerObject`). Freed (with their ivars) when this scope's
    /// `deinit()` runs.
    objects: std.ArrayList(*value.Object) = .empty,
    /// Where `objects` lives, if not `allocator`. An embedder running the
    /// evaluator on a collecting heap (`gc_heap.zig`) keeps the registry
    /// outside it, so the registry doesn't keep every object alive, and
    /// calls `pruneObjects` after each collection.
    objects_allocator: ?std.mem.Allocator = null,
    random_default: ?*value.Object = null,
    /// Set on a method call's scope to the slot that should receive the
    /// value of a `return` statement executed anywhere within that call
    /// (including inside a block yielded to from the method body) — this is
    /// what makes `return` inside a block a *non-local* return that exits
    /// the enclosing method rather than just the block.
    return_slot: ?*Value = null,
    /// The block (if any) passed to the method call this scope belongs to,
    /// available to `yield` within the method body.
    current_block: ?*value.Closure = null,
    /// Method metadata and evaluated positional arguments for `super`.
    current_function: ?*value.UserFunction = null,
    current_args: []const Value = &.{},
    /// Identifies which in-flight method call's `return_slot` a live
    /// `error.Return` is actually meant for (only meaningful on the root
    /// scope — see `root()`). A `callFunction` frame that catches
    /// `error.Return` but finds its own slot doesn't match this must
    /// re-raise rather than swallow it, so a non-local return from a block
    /// unwinds through any intermediate method calls (e.g. the method that
    /// yielded to the block) rather than stopping at the first one.
    pending_return_target: ?*Value = null,
    /// The value a `break` or `next` carries while `error.Break` /
    /// `error.Next` unwinds to the loop or block it ends (root scope only).
    pending_jump_value: Value = .{ .nil = {} },
    /// While a `break` unwinds out of a block (root scope only): the block
    /// literal it was written in (`nodeKey` of its body, 0 while it's still
    /// leaving a loop) and the scope that literal was evaluated in, which
    /// together identify the call the `break` ends.
    pending_break_block: usize = 0,
    pending_break_env: ?*anyopaque = null,
    /// The exception object built by `raise`/`fail`, set on the root scope
    /// right before returning `error.RaisedException`. The host can inspect
    /// this after an exception propagates beyond all rescue clauses.
    pending_exception: Value = .{ .nil = {} },
    /// Exception visible as `$!` while a rescue or ensure is running.
    current_exception: Value = .{ .nil = {} },
    /// Nesting depth of rescue bodies; `retry` is valid only there.
    rescue_depth: usize = 0,
    /// Set by `throw` right before returning `error.Thrown`: the tag it was
    /// thrown with and the value to deliver. Read (and cleared) by the
    /// innermost enclosing `catch` whose tag matches; a non-matching `catch`
    /// leaves these untouched and re-propagates the error for an outer one.
    pending_throw_tag: ?Value = null,
    pending_throw_value: Value = .{ .nil = {} },
    /// Lazily-created pseudo-classes backing `Object#class` for receivers
    /// with no real `*Class` of their own (e.g. `5.class` -> a cached
    /// "Integer" class), keyed by `Value.typeName()`. Owned by the root
    /// scope; freed by `deinit()`.
    builtin_classes: std.StringHashMapUnmanaged(*value.Class) = .empty,
    /// Set of `Object#freeze`d values, keyed by their heap pointer
    /// (`*Array`/`*Hash`/`*Object`/`*Class`, cast to `usize`). Only
    /// meaningful on the root scope. Value types have no entry here — they
    /// report `frozen?` as always `true` instead (see `eval.zig`).
    frozen: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// Host `std.Io` for the `File` builtins, set by the embedder (e.g.
    /// `main.zig`) on the root scope. `null` falls back to a global
    /// single-threaded instance (see `file.zig`'s `defaultIo`).
    io: ?std.Io = null,
    /// `$HOME`, used by `File.expand_path` to expand a leading `~`. Set by
    /// the embedder on the root scope; `null` makes `~` expansion an error.
    home_dir: ?[]const u8 = null,
    /// `$TMPDIR`, returned by `Dir.tmpdir` and used as the default location
    /// for `Tempfile`/`Dir.mktmpdir`. Set by the embedder on the root scope;
    /// `null` falls back to `/tmp`.
    tmp_dir: ?[]const u8 = null,
    /// `$TZ`, naming the local zone `Time` uses. Set by the embedder on the
    /// root scope; `null` falls back to `/etc/localtime`.
    time_zone: ?[]const u8 = null,
    /// The local zone, loaded from `time_zone` on first use.
    local_zone: ?time.Zone = null,
    /// The process environment `ENV` starts from. Set by the embedder on the
    /// root scope; `null` starts `ENV` empty.
    environ: ?*const std.process.Environ.Map = null,
    /// The `ENV` object, built from `environ` on first use.
    env_object: ?*value.Object = null,
    /// The script's command-line arguments, which `ARGV` holds. Set by the
    /// embedder on the root scope.
    argv: []const []const u8 = &.{},
    /// The `ARGV` array, built from `argv` on first use.
    argv_array: ?*value.Array = null,
    /// The `Process::Status` of the last child `Process.wait` reaped
    /// (`Process.last_status`), or `nil`.
    last_status: Value = .{ .nil = {} },
    /// `Signal.trap` handlers by signal number (0 is `EXIT`): a block
    /// (`.closure`) or a command String (`"IGNORE"`, `"DEFAULT"`,
    /// `"SYSTEM_DEFAULT"`, `"EXIT"`); `nil` ignores the signal. A signal
    /// with no entry has its default action.
    traps: std.AutoHashMapUnmanaged(u8, Value) = .empty,
    /// Set while trap handlers run, so a signal arriving meanwhile waits for
    /// them to finish instead of nesting.
    running_traps: bool = false,
    /// Parses the files `require`/`load` read. Set by the embedder on the
    /// root scope; `null` makes loading a source file raise `LoadError`.
    source_parser: ?SourceParser = null,
    /// Root-owned handles keep registered descriptors and callbacks valid.
    native_extensions: std.ArrayList(@import("extension.zig").Library) = .empty,
    /// The files `require`/`load` have parsed, released by `deinit()`.
    parsed_sources: std.ArrayList(ParsedSource) = .empty,
    /// Compiled `Fola::Web` templates, parsed once each: the parsed
    /// program by template path and compiled source (the parsed units
    /// themselves are kept in `parsed_sources`).
    template_cache: std.StringHashMapUnmanaged(ast.Node) = .empty,
    /// The directories `$LOAD_PATH` starts with (e.g. from `-I` and
    /// `$FOLALIB`). Set by the embedder on the root scope.
    lib_paths: []const []const u8 = &.{},
    /// The `$LOAD_PATH` array, built from `lib_paths` on first use.
    load_path: ?*value.Array = null,
    /// The `$LOADED_FEATURES` array: the feature `require` recorded for each
    /// file it loaded. Created on first use.
    loaded_features: ?*value.Array = null,
    /// The main script's path (`$0`). Set by the embedder on the root scope.
    script_path: ?[]const u8 = null,
    /// Current source path while evaluating a loaded file or the main script.
    active_path: ?[]const u8 = null,
    call_frame: ?*const CallFrame = null,
    /// An embedder may pause execution at `binding.irb` or `debugger`.
    debugger_hook: ?*const fn (binding: *value.BindingObject, writer: *std.Io.Writer) void = null,
    /// Byte offset of the text after the main script's `__END__` line, which
    /// `DATA` reads from. Set by the embedder; `null` leaves `DATA` undefined.
    data_offset: ?usize = null,
    /// The text after `__END__`, for a main script that isn't a file on
    /// disk (a program embedded in an executable). `DATA` then reads it from
    /// an anonymous file instead of reopening `script_path`.
    data_text: ?[]const u8 = null,
    /// The `DATA` File, opened on first use.
    data_object: ?*value.Object = null,
    /// A block's scope, which assignments see through to the scopes it
    /// closes over (see `assign()`).
    is_block: bool = false,
    /// Stops lexical lookup at an actor's private scope. The parent still
    /// connects the scope to the interpreter's scheduler and builtins.
    actor_boundary: bool = false,
    /// Set by `markEscaped()`: a closure that may outlive this scope's frame
    /// captured it, so `release()` leaves it alive.
    escaped: bool = false,
    /// A scope on the host stack (a `case`/`in` clause's pattern variables
    /// while its guard runs), which can't escape: `Kernel#binding` taken in
    /// one copies its locals instead of capturing it.
    transient: bool = false,
    /// The interpreter's threads (`thread.zig`'s `Scheduler`), created on
    /// the root scope by the first use of `Thread` or `Mutex`.
    threads: ?*anyopaque = null,
    /// Stops the interpreter's other threads; called by `deinit()` before
    /// anything they might still be using is freed. Set with `threads`.
    stop_threads: ?*const fn (root: *Environment) void = null,

    /// A scope nested in `parent`, or a root scope when `parent` is null.
    pub fn init(allocator: std.mem.Allocator, parent: ?*Environment) Environment {
        return .{ .allocator = allocator, .parent = parent, .vars = .empty, .functions = .empty };
    }

    /// A heap-allocated scope for a call frame (a method call, block call,
    /// or class body), released by `release()` when the frame ends — unless
    /// a closure that outlives the frame (e.g. a `Thread`'s block) captured
    /// it in the meantime; see `markEscaped()`.
    pub fn create(allocator: std.mem.Allocator, parent: ?*Environment) error{OutOfMemory}!*Environment {
        const scope = try allocator.create(Environment);
        scope.* = .init(allocator, parent);
        return scope;
    }

    /// End a frame made by `create()`: frees the scope, or leaves it to the
    /// allocator if it has escaped.
    pub fn release(self: *Environment) void {
        if (self.escaped) {
            // An escaped lexical scope may outlive the call sites that were
            // active when it was captured, and everything else its frame
            // pointed into on the host stack: the return slot, the caller's
            // argument slice and block. Code run in it later (a `Binding`'s
            // `eval`, a `Thread`'s block) then sees a finished frame — no
            // `return` target, no block to `yield` to.
            self.call_frame = null;
            self.return_slot = null;
            self.current_block = null;
            self.current_args = &.{};
            return;
        }
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    /// Keep this scope and every enclosing one alive past the end of their
    /// frames, for a closure over them that may run after the frames end.
    /// Only scopes made by `create()` (and the root) may escape: a scope on
    /// the stack can't outlive its frame.
    pub fn markEscaped(self: *Environment) void {
        var current: ?*Environment = self;
        while (current) |scope| : (current = scope.parent) scope.escaped = true;
    }

    /// Stop this scope's threads (a root scope's), then free everything it owns.
    pub fn deinit(self: *Environment) void {
        if (self.stop_threads) |stop| stop(self);
        if (self.spec_state) |spec| spec.deinit(self.allocator);
        var it = self.functions.valueIterator();
        while (it.next()) |f| self.allocator.destroy(f.*);
        self.functions.deinit(self.allocator);
        self.vars.deinit(self.allocator);
        self.constants.deinit(self.allocator);
        for (self.classes.items) |c| {
            c.deinit(self.allocator);
            self.allocator.destroy(c);
        }
        self.classes.deinit(self.allocator);
        for (self.objects.items) |o| {
            o.deinit(self.allocator);
            self.allocator.destroy(o);
        }
        self.objects.deinit(self.objects_allocator orelse self.allocator);
        for (self.native_extensions.items) |*extension| extension.close();
        self.native_extensions.deinit(self.allocator);
        self.builtin_classes.deinit(self.allocator);
        self.frozen.deinit(self.allocator);
        self.tainted.deinit(self.allocator);
        self.globals.deinit(self.allocator);
        self.traps.deinit(self.allocator);
        for (self.parsed_sources.items) |parsed| parsed.release(parsed.context);
        self.parsed_sources.deinit(self.allocator);
        self.template_cache.deinit(self.allocator);
    }

    /// Record `obj` in the root scope's registry, which frees it in
    /// `deinit()` unless a collection has already.
    pub fn registerObject(self: *Environment, obj: *value.Object) error{OutOfMemory}!void {
        const root_scope = self.root();
        profiler.noteObject(obj.class.name, @sizeOf(value.Object));
        try root_scope.objects.append(root_scope.objects_allocator orelse root_scope.allocator, obj);
    }

    /// Drop the registered objects `isLive` reports freed by a collection.
    pub fn pruneObjects(self: *Environment, context: *anyopaque, isLive: *const fn (context: *anyopaque, ptr: *const anyopaque) bool) void {
        var kept: usize = 0;
        for (self.objects.items) |obj| {
            if (!isLive(context, obj)) continue;
            self.objects.items[kept] = obj;
            kept += 1;
        }
        self.objects.shrinkRetainingCapacity(kept);
    }

    /// Define/overwrite a binding in this scope only (does not touch parents).
    pub fn set(self: *Environment, name: []const u8, val: Value) !void {
        try self.vars.put(self.allocator, name, val);
    }

    /// Assign to the local `name` as `name = val` does: the variable of that
    /// name already visible from this scope through enclosing blocks (up to
    /// the method body or top level they're written in), else a new one in
    /// this scope.
    pub fn assign(self: *Environment, name: []const u8, val: Value) !void {
        var scope = self;
        while (true) {
            if (scope.vars.getPtr(name)) |slot| {
                slot.* = val;
                return;
            }
            if (!scope.is_block) break;
            scope = scope.parent orelse break;
        }
        try self.set(name, val);
    }

    /// The scope holding the local `name` as visible from this one — this
    /// scope or one it sees through as a block (the scopes `assign()`
    /// searches) — or `null` if no such local is defined.
    pub fn findLocalScope(self: *Environment, name: []const u8) ?*Environment {
        var scope = self;
        while (true) {
            if (scope.vars.contains(name)) return scope;
            if (!scope.is_block) return null;
            scope = scope.parent orelse return null;
        }
    }

    /// Look up `name`, walking up the parent chain if not found locally.
    pub fn get(self: *const Environment, name: []const u8) ?Value {
        if (self.vars.get(name)) |v| return v;
        if (self.actor_boundary) return null;
        if (self.parent) |p| return p.get(name);
        return null;
    }

    /// Define/overwrite a method in this scope only (does not touch parents).
    /// Takes ownership of `func`; freed when this scope's `deinit()` runs.
    pub fn setFunction(self: *Environment, name: []const u8, func: *value.UserFunction) !void {
        try self.functions.put(self.allocator, name, func);
    }

    /// Look up a method named `name`, walking up the parent chain if not
    /// found locally.
    pub fn getFunction(self: *const Environment, name: []const u8) ?*value.UserFunction {
        if (self.functions.get(name)) |f| return f;
        if (self.actor_boundary) return null;
        if (self.parent) |p| return p.getFunction(name);
        return null;
    }

    /// Whether this scope runs inside an actor, where shared mutable state is
    /// off limits.
    pub fn insideActor(self: *const Environment) bool {
        if (self.actor_boundary) return true;
        if (self.parent) |p| return p.insideActor();
        return false;
    }

    /// Define/overwrite a constant binding in this scope only.
    pub fn setConstant(self: *Environment, name: []const u8, val: Value) !void {
        try self.constants.put(self.allocator, name, val);
    }

    /// Look up a constant, walking up the parent chain if not found locally.
    pub fn getConstant(self: *const Environment, name: []const u8) ?Value {
        if (self.constants.get(name)) |v| return v;
        if (self.actor_boundary) return null;
        if (self.parent) |p| return p.getConstant(name);
        return null;
    }

    /// Find the nearest enclosing class body's class object, walking up the
    /// parent chain so a `def` nested inside the class body (e.g. beneath an
    /// `if`) still registers its method on the class.
    pub fn findCurrentClass(self: *const Environment) ?*value.Class {
        if (self.current_class) |c| return c;
        if (self.parent) |p| return p.findCurrentClass();
        return null;
    }

    /// Find the `self` for the nearest enclosing method call or class body,
    /// walking up the parent chain (through any block scopes).
    pub fn findSelf(self: *const Environment) ?Value {
        if (self.current_self) |s| return s;
        if (self.parent) |p| return p.findSelf();
        return null;
    }

    /// The top-most scope in the parent chain. Method bodies run in a fresh
    /// scope parented on the root so they can call sibling methods (defs are
    /// typically registered at the top level) without inheriting the
    /// caller's local variables.
    pub fn root(self: *Environment) *Environment {
        var current: *Environment = self;
        while (current.parent) |p| current = p;
        return current;
    }

    /// Find the nearest enclosing method call's return slot, walking up the
    /// parent chain (through any block scopes) so `return` inside a block
    /// unwinds all the way to the method that yielded to it.
    pub fn findReturnSlot(self: *const Environment) ?*Value {
        if (self.return_slot) |s| return s;
        if (self.parent) |p| return p.findReturnSlot();
        return null;
    }

    /// Find the block passed to the nearest enclosing method call, walking
    /// up the parent chain so `yield` works from within nested scopes.
    pub fn getBlock(self: *const Environment) ?*value.Closure {
        if (self.current_block) |b| return b;
        if (self.parent) |p| return p.getBlock();
        return null;
    }

    /// The method whose body this scope (or the nearest enclosing one) runs.
    pub fn findCurrentFunction(self: *const Environment) ?*value.UserFunction {
        if (self.current_function) |f| return f;
        if (self.parent) |p| return p.findCurrentFunction();
        return null;
    }

    /// The arguments the current method was called with (for zsuper).
    pub fn findCurrentArgs(self: *const Environment) []const Value {
        if (self.current_function != null) return self.current_args;
        if (self.parent) |p| return p.findCurrentArgs();
        return &.{};
    }
};

test "get: undefined variable returns null" {
    var env = Environment.init(std.testing.allocator, null);
    defer env.deinit();

    try std.testing.expectEqual(@as(?Value, null), env.get("x"));
}

test "set/get: finds a variable defined directly in the current scope" {
    var env = Environment.init(std.testing.allocator, null);
    defer env.deinit();

    try env.set("x", .{ .integer = 42 });
    try std.testing.expectEqual(@as(i64, 42), env.get("x").?.integer);
}

test "set: overwriting an existing local binding updates the value" {
    var env = Environment.init(std.testing.allocator, null);
    defer env.deinit();

    try env.set("x", .{ .integer = 1 });
    try env.set("x", .{ .integer = 2 });
    try std.testing.expectEqual(@as(i64, 2), env.get("x").?.integer);
}

test "scope isolation: child bindings do not leak into the parent" {
    var parent = Environment.init(std.testing.allocator, null);
    defer parent.deinit();
    var child = Environment.init(std.testing.allocator, &parent);
    defer child.deinit();

    try child.set("x", .{ .integer = 1 });

    try std.testing.expectEqual(@as(?Value, null), parent.get("x"));
    try std.testing.expectEqual(@as(i64, 1), child.get("x").?.integer);
}

test "get: resolves a variable up multiple levels of the parent chain" {
    var grandparent = Environment.init(std.testing.allocator, null);
    defer grandparent.deinit();
    var parent = Environment.init(std.testing.allocator, &grandparent);
    defer parent.deinit();
    var child = Environment.init(std.testing.allocator, &parent);
    defer child.deinit();

    try grandparent.set("x", .{ .integer = 99 });

    try std.testing.expectEqual(@as(i64, 99), child.get("x").?.integer);
}

test "get: shadowing — nearer scope wins over an outer binding" {
    var parent = Environment.init(std.testing.allocator, null);
    defer parent.deinit();
    var child = Environment.init(std.testing.allocator, &parent);
    defer child.deinit();

    try parent.set("x", .{ .integer = 1 });
    try child.set("x", .{ .integer = 2 });

    try std.testing.expectEqual(@as(i64, 1), parent.get("x").?.integer);
    try std.testing.expectEqual(@as(i64, 2), child.get("x").?.integer);
}

test "Locals: inline, heap and indexed storage keep every binding" {
    const allocator = std.testing.allocator;
    var locals: Locals = .empty;
    defer locals.deinit(allocator);
    var names: [40][8]u8 = undefined;
    for (0..40) |i| {
        const name = try std.fmt.bufPrint(&names[i], "v{d}", .{i});
        try locals.put(allocator, name, .{ .integer = @intCast(i) });
        for (0..i + 1) |j| {
            var buf: [8]u8 = undefined;
            const lookup = try std.fmt.bufPrint(&buf, "v{d}", .{j});
            try std.testing.expectEqual(@as(i64, @intCast(j)), locals.get(lookup).?.integer);
        }
    }
    try locals.put(allocator, "v3", .{ .integer = 99 });
    try std.testing.expectEqual(@as(usize, 40), locals.count());
    try std.testing.expectEqual(@as(i64, 99), locals.get("v3").?.integer);
    try std.testing.expect(locals.get("missing") == null);
    var it = locals.keyIterator();
    var seen: usize = 0;
    while (it.next()) |name| : (seen += 1) {
        var buf: [8]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "v{d}", .{seen}), name.*);
    }
    try std.testing.expectEqual(@as(usize, 40), seen);
}
