//! Bytecode execution engine for the Fola VM.
//!
//! `VM.run()` walks a compiled `Chunk`'s instruction stream (see
//! `compiler.zig`), dispatching each opcode via a `switch` and operating on
//! a `Stack` of `Value`s (see `stack.zig`): stack operations (`push_const`,
//! `push_local`, `push_self`, `set_local`, `pop`, `dup`, `swap`), literals
//! (`push_nil`/`push_true`/`push_false`), arithmetic/comparison/logical
//! binary ops, `negate`/`not_op`, conditional/unconditional jumps
//! (`jump`, `jump_if_false`, `jump_if_true` — control flow for `if`,
//! `unless`, `while`), function invocation (`call`, `return_op`), method
//! dispatch (`call_method`: `puts`/`print` builtins, plus class-based lookup
//! through included modules, the superclass chain, and `method_missing`,
//! with per-call-site inline caches), ivars (`get_ivar`/`set_ivar`), blocks
//! (`yield_op`/`return_block`), exceptions (`raise`, `push_handler`,
//! `pop_handler`, `retry_op`), and runtime class/module definition
//! (`define_class`, `define_module`, `exec_class_body`, `define_method`,
//! `push_constant`), and globals (`push_global`/`set_global`). The compiler
//! emits all of these; blocks additionally use `call_method_block`,
//! `push_upvalue`/`set_upvalue` and `block_given`, and `begin`/`rescue`
//! uses `match_exception` and `build_exception` (see `instructions.zig`).
//! Failures the VM detects itself (`1 / 0`, a missing method, a wrong
//! argument count, ...) surface as Zig errors (`DivisionByZero`, ...) from
//! the instruction that failed, and `execute` raises the Ruby exception
//! for each (see `exceptions.zig`, shared with the tree-walker), so
//! `rescue` catches them. Calls nest at most `max_frames` deep before
//! raising `SystemStackError`. An exception's backtrace is taken where it
//! is first raised, from the chunk's source line table and the call each
//! frame records (`CallFrame.call_ip`; see `backtrace`). Binary operators
//! follow the tree-walker's `evalBinaryValues` (`eval.zig`) for every
//! operand type the VM can produce, including `"ab" * 3` (repeat),
//! `array << x` (append in place) and `"a" << "b"` (concatenate).
//!
//! Built-in methods of core values (`5.times { }`, `2.5.round`,
//! `:a.to_s`, `p`, ...) come from the standard library shared with the
//! tree-walker (`builtins.zig`), through `VMContext`. A built-in that runs
//! a block re-enters the dispatch loop (`callBlock`, `execute`).
//!
//! `Thread`, `Mutex`, `Queue`, `ConditionVariable`, `Fiber` and `Ractor`
//! come from `vm_threads.zig`: each Ruby thread runs on an OS thread, one
//! at a time, and `ThreadState` is what each has of its own (stack,
//! frames, handlers), swapped into the VM's fields when it takes its turn.
//!
//! Arrays, hashes and ranges come from `build_array`, `build_hash`,
//! `append_splat` and `build_range`. A range is an `Object` of the builtin
//! `Range` class carrying `native_range`, the same representation the
//! tree-walker uses. `x[i]` and `x[i] = v` are `call_method`s of `[]`/`[]=`
//! that `execCallMethod` answers natively for Arrays, Hashes and Strings
//! (see `execCollectionBuiltin`), along with Range's own methods.
//!
//! Locals for every in-flight call live in the same operand stack (see
//! `stack.zig`), each call claiming a window starting at its `CallFrame.bp`
//! (base pointer). `pushFrame`/`popFrame` open and close that window:
//! pushing captures the current stack depth as the new frame's `bp`;
//! popping discards everything from `bp` onward, so a callee's locals never
//! leak into its caller and are cleaned up automatically on return. `run()`
//! pushes an implicit top-level frame (bp = 0) before executing any
//! bytecode, since every `push_local`/`set_local` needs an active frame to
//! resolve against.
//!
//! `call` (see `execCall`) instead opens its callee's locals window
//! directly under its already-on-stack arguments (via `pushFrameAt`), so
//! params land in locals 0..argc-1 with no extra copying, and saves the
//! caller's resume point in the caller's (now second-from-top) frame's
//! `ip` field. `return_op` reverses this: pop the return value, pop the
//! callee's frame (which also discards its locals/args window down to its
//! `bp`), and — unless that was the implicit top-level frame — resume at
//! the new top frame's saved `ip` with the return value pushed back on.

const std = @import("std");
const value = @import("value");
const ast = @import("ast");
const instructions = @import("instructions");
const compiler = @import("../compiler/compiler.zig");
const stack_mod = @import("stack.zig");
const frame_mod = @import("frame.zig");
const gc_heap = @import("gc_heap.zig");
const builtin = @import("builtin");
const intern_mod = @import("intern.zig");
const inline_cache_mod = @import("inline_cache.zig");
const args_mod = @import("args.zig");
const array_mod = @import("array.zig");
const hash_mod = @import("hash.zig");
const string = @import("string.zig");
const builtins = @import("builtins.zig");
const exceptions = @import("exceptions.zig");
const source_env = @import("env.zig");
const vm_file = @import("file.zig");
const loading = @import("loading.zig");
const threads = @import("thread.zig");
const vm_bridge = @import("vm_bridge.zig");
const vm_json = @import("vm_json.zig");
const vm_threads = @import("vm_threads.zig");

const Value = value.Value;
const OpCode = instructions.OpCode;
const Chunk = compiler.Chunk;
const Stack = stack_mod.Stack;
/// One activation on the frame stack.
pub const CallFrame = frame_mod.CallFrame;
/// A frame a block on another thread was written in.
pub const Env = frame_mod.Env;

/// Why bytecode execution failed.
pub const Error = stack_mod.Error || error{
    /// `runInput` was called on a VM with no `locals_parser`.
    NoParser,
    InvalidOpcode,
    TypeMismatch,
    /// `div`/`mod` by zero.
    DivisionByZero,
    /// `popFrame` called with no frames on the frame stack.
    FrameUnderflow,
    /// A local was accessed with no active call frame.
    NoActiveFrame,
    /// A call supplied too few or too many positional arguments for the
    /// callee's parameters.
    ArityMismatch,
    /// A call left out a required keyword argument (`def f(k:)`).
    MissingKeyword,
    /// A call passed a keyword argument the callee doesn't declare and has
    /// no `**kwrest` to collect.
    UnknownKeyword,
    /// A method has a parameter with a default past the first
    /// `args.max_defaults` (64) parameters.
    TooManyParameters,
    /// A builtin (e.g. `puts`) failed to write to the VM's output writer.
    WriteFailed,
    /// `call_method` found no matching method on the receiver's class (or
    /// singleton) chain, and no `method_missing` fallback either.
    UnknownMethod,
    /// `yield` executed with no block passed to the current call.
    NoBlockGiven,
    /// `raise` found no handler (pushed by `push_handler`) whose class
    /// matched the raised value's class/superclass chain. The raised value
    /// itself is left in `VM.uncaught_exception` for the caller to inspect.
    UncaughtException,
    /// `pop_handler` executed with no handler on the handler stack.
    HandlerUnderflow,
    /// `retry` executed outside a handler body (no handler has been
    /// dispatched to yet).
    InvalidRetry,
    /// `push_constant` named a constant no `define_class`/`define_module`
    /// has created.
    UndefinedConstant,
    /// `define_class` reopened an existing class with a different
    /// superclass (Ruby's "superclass mismatch for class Foo").
    SuperclassMismatch,
    /// A builtin got an argument it can't use (`"ab" * -1`), as the
    /// tree-walker's `ArgumentError`.
    ArgumentError,
    /// An out-of-range index, as the tree-walker's `IndexError`.
    IndexError,
    /// A missing Hash key, as the tree-walker's `KeyError`.
    KeyError,
    /// An exception is on its way out of a block a built-in ran, to a
    /// handler in the code that called the built-in. Never escapes `run`.
    Unwind,
    /// Calls nested more than `VM.max_frames` deep, or deep enough to
    /// threaten the native stack (see `exceptions.stackExhausted`).
    SystemStackError,
    /// The running thread was killed (`Thread#kill`, `Thread.exit`, or the
    /// program ending): it unwinds to the top of its stack without running
    /// `rescue`/`ensure` clauses. Never escapes `run`.
    ThreadKilled,
};

/// The message for a failure the VM is reporting as a Zig error, when it
/// knows more than `exceptions.forError` does (see `VM.fail`).
const Failure = struct {
    err: anyerror,
    message: []const u8,
};

/// An exception handler registered by `push_handler`, covering the
/// protected region that starts right after it. See `instructions.zig`'s
/// "-- Exceptions --" section for the overall design (handler stack,
/// class matching, `ensure`-as-catch-all, `retry`).
pub const Handler = struct {
    /// The class a raised value's class/superclass chain must reach to
    /// match this handler. `null` (see `VM.CATCH_ALL_CLASS`) matches any
    /// exception — used for both a bare `rescue` and for `ensure`.
    class: ?*value.Class,
    /// Absolute bytecode offset of this handler's body.
    handler_ip: usize,
    /// Absolute bytecode offset of the start of the protected region this
    /// handler covers — where `retry` resumes.
    retry_ip: usize,
    /// Operand-stack depth to restore before pushing the raised value, and
    /// call-frame depth to restore, when this handler catches. Captured at
    /// `push_handler` time, i.e. before the protected region ran.
    stack_len: usize,
    frame_len: usize,
};

/// What each thread of a program has of its own: its position in the code,
/// operand stack, call frames and exception handlers. A `VM` runs one
/// thread at a time (the others wait for the interpreter lock, see
/// `thread.zig`), and holds the running thread's state in its own fields;
/// when the lock changes hands, `VM.captureState` saves those into the
/// state of the thread giving it up, and `VM.installState` loads the next
/// thread's. Everything else a `VM` has (constants, globals, classes, the
/// heap) is shared by every thread.
///
/// A state allocated from the VM's heap is found by the collector through
/// the `Thread` that owns it, so each thread's stack, frames and handlers
/// are roots as long as the thread is.
pub const ThreadState = struct {
    ip: usize = 0,
    inst_ip: usize = 0,
    stack: Stack = .{},
    frames: std.ArrayListUnmanaged(CallFrame) = .empty,
    handlers: std.ArrayListUnmanaged(Handler) = .empty,
    active_handler: ?Handler = null,
    uncaught_exception: Value = .{ .nil = {} },
    unwinding: Value = .{ .nil = {} },
    floor: usize = 0,
    current_exception: Value = .{ .nil = {} },
    failure: ?Failure = null,
    calling: ?*value.UserFunction = null,
    /// The frames of this thread that blocks running on other threads were
    /// written in (see `frame.Env`), so their locals survive the frames.
    captures: std.ArrayListUnmanaged(*Env) = .empty,
    /// For a thread, fiber or Ractor started from a block: the frame that
    /// block was written in, which its `push_upvalue`/`set_upvalue` reach.
    env: ?*Env = null,
};

/// What marks `main` (see `VM.main_object`): its `Object.native_ffi` points
/// here. Nothing reads through it.
var main_marker: u8 = 0;

/// The bytecode interpreter: executes a compiled `Chunk` on an operand stack
/// and a stack of call frames.
pub const VM = struct {
    allocator: std.mem.Allocator,
    /// The code being run. `require`/`load` append the files they load to
    /// it (see `loadSource`), so it must be allocated from `backing`.
    chunk: *Chunk,
    ip: usize = 0,
    stack: Stack = .{},
    frames: std.ArrayListUnmanaged(CallFrame) = .empty,
    /// User-defined global variables (`$name = value`), keyed by name
    /// including the `$`. Read by `push_global`, written by `set_global`.
    /// An unset global reads as `nil`, as in Ruby.
    globals: std.StringHashMapUnmanaged(Value) = .empty,
    /// What `$0`/`$PROGRAM_NAME` read as: the running script's path, set
    /// by whoever embeds the VM. `null` reads as `nil`, as on the
    /// tree-walker when it has no script path.
    program_name: ?[]const u8 = null,
    /// Active exception handlers, innermost (most recently pushed) last.
    /// `raise` pops from the top, discarding non-matching handlers as it
    /// searches.
    handlers: std.ArrayListUnmanaged(Handler) = .empty,
    /// The handler most recently dispatched to by `raise`, i.e. the one
    /// whose body is currently executing. `retry` re-registers it and
    /// jumps back to its `retry_ip`. `null` outside a handler body.
    active_handler: ?Handler = null,
    /// The value `raise` was unwinding with when it found no matching
    /// handler (see `Error.UncaughtException`). Only meaningful right
    /// after `run()` reports that error.
    uncaught_exception: Value = .{ .nil = {} },
    /// The exception `error.Unwind` is carrying (see `execRaise`).
    unwinding: Value = .{ .nil = {} },
    /// The frame depth at which the innermost block a built-in is running
    /// (`callBlock`) was called, or 0 outside one. A handler at or below it
    /// is out of reach of the current dispatch loop.
    floor: usize = 0,
    /// Per call site: the built-in last called there, and for which kind of
    /// receiver (see `callSharedBuiltin`).
    builtin_caches: std.AutoHashMapUnmanaged(usize, BuiltinCache) = .empty,
    /// The exception most recently caught by a handler: what a bare
    /// `raise` (`build_exception 0`) re-raises. `nil` until one is caught.
    current_exception: Value = .{ .nil = {} },
    /// The message for the failure on its way to `execute` (see `fail`).
    failure: ?Failure = null,
    /// Code offset where the instruction being executed starts: what a
    /// backtrace's innermost entry, and a frame's `call_ip`, point at.
    inst_ip: usize = 0,
    /// The function the latest `call` instruction called, naming that call
    /// in a backtrace if it fails before its frame starts (see
    /// `currentLabel`).
    calling: ?*value.UserFunction = null,
    /// The running thread's `ThreadState.captures`.
    captures: std.ArrayListUnmanaged(*Env) = .empty,
    /// The collected heap every value the VM creates at run time lives on
    /// (see `gc_heap.zig`, which the tree-walker uses too): `allocator`
    /// allocates from it. It finds what's live by scanning the machine
    /// stack, the VM struct (`run` registers it as a root) and every block
    /// reachable from them, so strings, arrays, hashes, objects, classes,
    /// big integers and the VM's own stacks and tables need no
    /// per-type bookkeeping. `deinit` frees it whole.
    heap: *gc_heap.Heap,
    /// What `heap` and `strings`' table are allocated from.
    backing: std.mem.Allocator,
    /// Runtime string interning table (see `intern.zig`): dedupes strings
    /// produced after compilation (concatenation, `upcase`, etc.), on top
    /// of `ConstantPool`'s compile-time literal interning. Use
    /// `internString` rather than reaching in here directly. A weak set:
    /// the table lives in `backing`, outside the collected heap, so it
    /// doesn't keep the strings alive, and it drops the collected ones
    /// after every sweep (see `pruneStrings`). It's allocated, rather than
    /// a field, so that hook can point at it while the VM moves.
    strings: *intern_mod.Interner,
    /// Runtime symbol table (see `intern.zig`): assigns each distinct
    /// symbol name a stable `u32` id for fast (integer, not string)
    /// comparison. Use `internSymbol`/`symbolName` rather than reaching in
    /// here directly.
    symbols: intern_mod.SymbolTable = .{},
    /// Per-call-site polymorphic inline caches for `call_method` dispatch
    /// (see `inline_cache.zig`), keyed by the call site's bytecode offset
    /// (stable for the lifetime of `chunk`, since it never mutates once
    /// compiled). Populated lazily by `execCallMethod` on its first visit
    /// to each call site.
    inline_caches: std.AutoHashMapUnmanaged(usize, inline_cache_mod.InlineCache) = .empty,
    /// Classes and modules created at runtime by `define_class` /
    /// `define_module`. Their method tables point at constant-pool-owned
    /// `UserFunction`s, whose `owner` points back at them from memory the
    /// collector doesn't scan, so this list keeps every class alive (as a
    /// named constant would in Ruby).
    classes: std.ArrayListUnmanaged(*value.Class) = .empty,
    /// Top-level constants (`Foo`, `MAX = 10` outside any class body), and
    /// the core classes once created (see `builtin_classes`). Constants
    /// defined in a class or module body live in its `Class.constants`.
    named_constants: std.StringHashMapUnmanaged(Value) = .empty,
    /// The top-level `self`: `main`, an `Object` that prints as "main"
    /// (see `main_marker`). A `def` at the top level defines a private
    /// method on `Object`, so every object, class and value reaches it by
    /// an ordinary lookup. `nil` until `run` creates it.
    main_object: Value = .{ .nil = {} },
    /// Where the main program's code ends, once files loaded by `require`
    /// are compiled after it: running off its end stops there instead of
    /// running into them (each of those ends with its own `return_op`).
    /// `maxInt` while nothing is loaded.
    main_end: usize = std.math.maxInt(usize),
    /// The names of the variables of the top-level frame a session keeps
    /// between inputs (see `startSession`), by slot.
    session_locals: std.ArrayListUnmanaged([]const u8) = .empty,
    /// The variables in scope at the `call_method` the last `scope_hint`
    /// preceded (the one starting at `scope_hint_ip`), for `eval`.
    scope_hint: []const u8 = "",
    scope_hint_ip: usize = std.math.maxInt(usize),
    /// The argument count `spread_args` pushed, which the call right after
    /// it uses instead of its operand.
    spread_argc: ?usize = null,
    /// The `self` the next block started should take instead of its
    /// enclosing frame's: for code `instance_eval` and `class_eval` run.
    eval_self: ?Value = null,
    /// How `require`/`require_relative`/`load` turn a file into a syntax
    /// tree (e.g. `compiler/loader.zig`'s `parseSource`). Without one they
    /// raise `LoadError`, as the tree-walker does.
    parser: ?source_env.SourceParser = null,
    /// What `runInput` and `eval` parse code with, since that code sees
    /// variables the parser must know (e.g. `loader.parseWithLocals`).
    locals_parser: ?source_env.LocalsParser = null,
    /// What `require` reads files with. `null` reads the real file system.
    io: ?std.Io = null,
    /// The script's command-line arguments (`ARGV`).
    argv: []const []const u8 = &.{},
    /// The process environment `ENV` starts from.
    environ: ?*const std.process.Environ.Map = null,
    /// Where a temporary file goes, and the time zone (`TMPDIR`, `TZ`).
    tmp_dir: ?[]const u8 = null,
    time_zone: ?[]const u8 = null,
    /// Where the text after the script's `__END__` starts (`DATA`), or
    /// the text itself.
    data_offset: ?usize = null,
    data_text: ?[]const u8 = null,
    /// The blocks `at_exit` registered, run last-registered first when the
    /// program ends normally.
    at_exit_blocks: std.ArrayListUnmanaged(*value.Closure) = .empty,
    /// What runs the tree-walker's built-in methods (see `vm_bridge.zig`).
    bridge: ?*vm_bridge.State = null,
    /// The directories `$LOAD_PATH` starts with (`-I` directories,
    /// `$FOLALIB`, the paths of installed folagem packages), as for
    /// `Environment.lib_paths`.
    lib_paths: []const []const u8 = &.{},
    /// What a `~/` path expands to.
    home_dir: ?[]const u8 = null,
    /// `$LOAD_PATH`, made from `lib_paths` when first needed.
    load_path: ?*value.Array = null,
    /// `$LOADED_FEATURES`: what each `require` has loaded, so that no file
    /// loads twice. Made when first needed.
    loaded_features: ?*value.Array = null,
    /// The files `require`/`load` parsed: what their functions and
    /// parameters refer to, released by `deinit`.
    parsed_sources: std.ArrayListUnmanaged(source_env.ParsedSource) = .empty,
    /// The file names the chunk's code records (`Chunk.files`), freed by
    /// `deinit`.
    owned_paths: std.ArrayListUnmanaged([]u8) = .empty,
    /// The names the loaded files' code refers to (see
    /// `Compiler.compileOnto`), freed by `deinit`.
    loaded_names: std.ArrayListUnmanaged(std.heap.ArenaAllocator) = .empty,
    /// Output sink for builtins (`puts`/`print`).
    writer: *std.Io.Writer,
    /// Runs the program's threads, once it has started one (see
    /// `vm_threads.zig`). `null` while the program has only one.
    scheduler: ?*threads.Scheduler = null,

    /// Sentinel `push_handler` class-pool index meaning "matches any
    /// exception" — used for a bare `rescue` and for `ensure`. Reserves the
    /// very last constant-pool slot (index `maxInt(u32)`), which no
    /// realistic program's constant pool reaches.
    pub const CATCH_ALL_CLASS: u32 = instructions.CATCH_ALL_CLASS;

    /// How deep calls (methods and blocks) may nest before the next one
    /// raises `SystemStackError`, about where Ruby stops by default.
    pub const max_frames = 10_000;

    /// A VM ready to run `chunk`, printing to `writer`, on a new collected
    /// heap allocated from `backing`.
    ///
    /// `FOLA_GC_STRESS=N` collects every N allocations, as it does for the
    /// tree-walker (`zig build test-vm-gc-stress` runs every VM test so).
    pub fn init(backing: std.mem.Allocator, chunk: *Chunk, writer: *std.Io.Writer) Error!VM {
        const heap = gc_heap.Heap.create(backing, @frameAddress()) catch return error.OutOfMemory;
        errdefer heap.destroy();
        const strings = backing.create(intern_mod.Interner) catch return error.OutOfMemory;
        strings.* = .{};
        heap.after_sweep = .{ .context = strings, .func = pruneStrings };
        if (builtin.link_libc) if (std.c.getenv("FOLA_GC_STRESS")) |setting| {
            heap.stress_interval = std.fmt.parseInt(usize, std.mem.span(setting), 10) catch 0;
            // Tests elsewhere in the binary (threads, FFI) may have turned
            // collection off for the process; the VM runs none of those.
            if (builtin.is_test) gc_heap.unblockCollectionForTesting();
        };
        return .{
            .allocator = heap.allocator(),
            .heap = heap,
            .backing = backing,
            .strings = strings,
            .chunk = chunk,
            .writer = writer,
        };
    }

    /// Save the running thread's state into `st`.
    pub fn captureState(self: *const VM, st: *ThreadState) void {
        st.ip = self.ip;
        st.inst_ip = self.inst_ip;
        st.stack = self.stack;
        st.frames = self.frames;
        st.handlers = self.handlers;
        st.active_handler = self.active_handler;
        st.uncaught_exception = self.uncaught_exception;
        st.unwinding = self.unwinding;
        st.floor = self.floor;
        st.current_exception = self.current_exception;
        st.failure = self.failure;
        st.calling = self.calling;
        st.captures = self.captures;
    }

    /// Make `st` the running thread's state.
    pub fn installState(self: *VM, st: *const ThreadState) void {
        self.ip = st.ip;
        self.inst_ip = st.inst_ip;
        self.stack = st.stack;
        self.frames = st.frames;
        self.handlers = st.handlers;
        self.active_handler = st.active_handler;
        self.uncaught_exception = st.uncaught_exception;
        self.unwinding = st.unwinding;
        self.floor = st.floor;
        self.current_exception = st.current_exception;
        self.failure = st.failure;
        self.calling = st.calling;
        self.captures = st.captures;
    }

    /// Free everything the VM allocated: its whole heap, and the string
    /// table. Values it returned become invalid.
    pub fn deinit(self: *VM) void {
        vm_threads.shutdown(self);
        for (self.parsed_sources.items) |parsed| parsed.release(parsed.context);
        self.parsed_sources.deinit(self.backing);
        for (self.owned_paths.items) |path| self.backing.free(path);
        self.owned_paths.deinit(self.backing);
        for (self.loaded_names.items) |*names| names.deinit();
        self.loaded_names.deinit(self.backing);
        self.session_locals.deinit(self.backing);
        self.strings.deinitTable(self.backing);
        self.backing.destroy(self.strings);
        self.heap.destroy();
        self.* = undefined;
    }

    /// `heap`'s after-sweep hook: drop the strings the sweep freed from
    /// the weak `strings` table.
    fn pruneStrings(context: *anyopaque, heap: *gc_heap.Heap) void {
        const strings: *intern_mod.Interner = @ptrCast(@alignCast(context));
        strings.prune(heap, struct {
            fn isLive(h: *gc_heap.Heap, s: []const u8) bool {
                // An empty copy was never allocated.
                return s.len == 0 or h.isAllocated(s.ptr);
            }
        }.isLive);
    }

    /// Run a full collection now (if the platform supports one).
    pub fn collectGarbage(self: *VM) void {
        self.heap.collect();
    }

    /// Deduplicate `s` against every runtime string seen so far, returning
    /// the shared canonical copy (see `intern.Interner`). Intended for
    /// runtime string-producing sites (concatenation, `upcase`, `gsub`, …)
    /// that want repeated identical results to share memory instead of
    /// each allocating their own copy.
    pub fn internString(self: *VM, s: []const u8) Error![]const u8 {
        return self.strings.internIn(self.backing, self.allocator, s) catch return error.OutOfMemory;
    }

    /// Resolve `s` to its stable symbol id, assigning one on first sight
    /// (see `intern.SymbolTable`). Callers that hold onto the id can
    /// compare two symbols with `==` instead of `std.mem.eql`.
    pub fn internSymbol(self: *VM, s: []const u8) Error!u32 {
        return self.symbols.idFor(self.allocator, s) catch return error.OutOfMemory;
    }

    /// The name registered for a symbol id previously returned by
    /// `internSymbol`.
    pub fn symbolName(self: *const VM, id: u32) []const u8 {
        return self.symbols.nameFor(id);
    }

    /// Allocate a new, empty (no ivars set) `Object` of `class` on the
    /// collected heap. The single allocation choke-point every VM-created
    /// object passes through — e.g. the `new` builtin in `execCallMethod`.
    pub fn allocateObject(self: *VM, class: *value.Class) Error!*value.Object {
        const obj = self.allocator.create(value.Object) catch return error.OutOfMemory;
        obj.* = .{ .class = class };
        return obj;
    }

    /// Push a new call frame, opening a fresh local-variable window at the
    /// current top of the operand stack.
    pub fn pushFrame(
        self: *VM,
        allocator: std.mem.Allocator,
        function: ?*value.UserFunction,
        block: ?*value.Closure,
        self_value: Value,
    ) Error!void {
        try self.pushFrameAt(allocator, self.stack.len(), function, block, self_value);
    }

    /// Push a new call frame with an explicit `bp`, rather than one derived
    /// from the current stack depth. Used by `call` to reuse a callee's
    /// already-on-stack arguments as its locals 0..argc-1, instead of
    /// popping them and re-pushing.
    fn pushFrameAt(
        self: *VM,
        allocator: std.mem.Allocator,
        bp: usize,
        function: ?*value.UserFunction,
        block: ?*value.Closure,
        self_value: Value,
    ) Error!void {
        if (self.frames.items.len >= max_frames) return error.SystemStackError;
        self.frames.append(allocator, .{
            .function = function,
            .bp = bp,
            .block = block,
            .self = self_value,
        }) catch return error.OutOfMemory;
    }

    /// Pop the current call frame, discarding its local-variable window
    /// (everything on the operand stack from its `bp` onward) so the
    /// caller's stack depth is restored exactly as it was before the call.
    pub fn popFrame(self: *VM) Error!CallFrame {
        if (self.captures.items.len != 0 and self.frames.items.len != 0) try self.detachFrames(self.frames.items.len - 1);
        const frame = self.frames.pop() orelse return error.FrameUnderflow;
        self.stack.items.shrinkRetainingCapacity(frame.bp);
        return frame;
    }

    /// Before the frames from index `keep` up are dropped: those that
    /// blocks on other threads were written in (`captures`) hand their
    /// locals over to the blocks (see `frame.Env`).
    pub fn detachFrames(self: *VM, keep: usize) Error!void {
        var i = self.captures.items.len;
        while (i > 0) {
            i -= 1;
            const env = self.captures.items[i];
            if (env.index < keep or env.index >= self.frames.items.len) continue;
            const from = self.frames.items[env.index].bp;
            const to = if (env.index + 1 < self.frames.items.len) self.frames.items[env.index + 1].bp else self.stack.len();
            env.locals = self.allocator.dupe(Value, self.stack.items.items[from..@max(from, @min(to, self.stack.len()))]) catch return error.OutOfMemory;
            env.state = null;
            _ = self.captures.swapRemove(i);
        }
    }

    /// The currently executing frame, or `null` if the frame stack is empty.
    pub fn currentFrame(self: *const VM) ?*const CallFrame {
        if (self.frames.items.len == 0) return null;
        return &self.frames.items[self.frames.items.len - 1];
    }

    /// Read local slot `slot` of the current frame (`bp + slot` in the
    /// operand stack). A slot never written this call reads as `nil`,
    /// matching an uninitialized Ruby local.
    pub fn getLocal(self: *const VM, slot: u16) Value {
        const frame = self.currentFrame() orelse return .{ .nil = {} };
        const idx = frame.bp + slot;
        if (idx >= self.stack.len()) return .{ .nil = {} };
        return self.stack.items.items[idx];
    }

    /// Write local slot `slot` of the current frame, growing the operand
    /// stack (padding intervening slots with `nil`) if this is the first
    /// write to a slot beyond the stack's current depth.
    pub fn setLocal(self: *VM, allocator: std.mem.Allocator, slot: u16, val: Value) Error!void {
        const frame = self.currentFrame() orelse return error.NoActiveFrame;
        const idx = frame.bp + slot;
        while (self.stack.len() <= idx) {
            try self.stack.push(allocator, .{ .nil = {} });
        }
        self.stack.items.items[idx] = val;
    }

    /// Execute `push_local slot`: push the current frame's local `slot`
    /// onto the top of the operand stack.
    pub fn execGetLocal(self: *VM, allocator: std.mem.Allocator, slot: u16) Error!void {
        try self.stack.push(allocator, self.getLocal(slot));
    }

    /// Execute `set_local slot`: pop the top of the operand stack and store
    /// it into the current frame's local `slot`.
    pub fn execSetLocal(self: *VM, allocator: std.mem.Allocator, slot: u16) Error!void {
        const v = try self.stack.pop();
        try self.setLocal(allocator, slot, v);
    }

    /// Execute `get_ivar name_idx`: push instance variable `name_idx`
    /// (a `.symbol` constant, e.g. `@count`) of the current frame's `self`
    /// — `.object`/`.class` both carry an `ivars` table (matching
    /// `eval.zig`'s tree-walker). An unset ivar reads as `nil`, matching an
    /// uninitialized Ruby ivar; any other `self` (e.g. the top-level
    /// frame's `nil`) also reads as `nil` rather than erroring.
    fn execGetIvar(self: *VM) Error!void {
        const name_idx = self.readPool();
        const name = self.chunk.constants.get(name_idx).symbol;
        const self_value = self.currentFrame().?.self;
        const val = switch (self_value) {
            .object => |o| o.ivars.get(name) orelse Value{ .nil = {} },
            .class => |c| c.ivars.get(name) orelse Value{ .nil = {} },
            else => Value{ .nil = {} },
        };
        try self.stack.push(self.allocator, val);
    }

    /// Execute `set_ivar name_idx`: pop the top of the operand stack and
    /// store it into instance variable `name_idx` of the current frame's
    /// `self`. `self` must be `.object` or `.class` — anything else (e.g.
    /// top-level `nil` self) reports `TypeMismatch`, since there's nowhere
    /// to store the ivar.
    fn execSetIvar(self: *VM) Error!void {
        const name_idx = self.readPool();
        const name = self.chunk.constants.get(name_idx).symbol;
        const val = try self.stack.pop();
        switch (self.currentFrame().?.self) {
            .object => |o| o.ivars.put(self.allocator, name, val) catch return error.OutOfMemory,
            .class => |c| c.ivars.put(self.allocator, name, val) catch return error.OutOfMemory,
            else => return error.TypeMismatch,
        }
    }

    /// Execute `call argc has_block`: invoke the function value sitting
    /// below its `argc` arguments on the operand stack.
    ///
    /// When `has_block` is set, a block (`.closure`) value is expected on
    /// top of the operand stack, above the args — i.e. the compiled call
    /// site pushes it last, matching Ruby's `foo(a, b) { |x| ... }` syntax
    /// (args, then the trailing block literal). It's popped and threaded
    /// into the callee's frame, available there to `yield`.
    ///
    /// The callee slot is removed by shifting the arguments down over it
    /// (rather than popping args into a temporary buffer and re-pushing),
    /// so the arguments end up occupying exactly the callee frame's locals
    /// 0..argc-1 with no copying beyond the shift — `pushFrameAt` then opens
    /// the new frame's window right there. `self` is inherited from the
    /// caller's frame: this ISA slice has no receiver-based dispatch yet
    /// (see `execCallMethod`), so a plain function call doesn't rebind it.
    fn execCall(self: *VM) Error!void {
        const argc: usize = self.readByte();
        const has_block = self.readByte() != 0;

        var block: ?*value.Closure = null;
        if (has_block) {
            block = switch (try self.stack.pop()) {
                .closure => |c| c,
                else => return error.TypeMismatch,
            };
        }

        if (self.stack.len() < argc + 1) return error.StackUnderflow;
        const callee_idx = self.stack.len() - argc - 1;
        const callee = self.stack.items.items[callee_idx];
        const func = switch (callee) {
            .function => |f| f,
            else => return error.TypeMismatch,
        };
        const caller_self = self.currentFrame().?.self;
        self.calling = func;
        try self.invokeBytecodeMethod(func, argc, callee_idx, caller_self, block);
    }

    /// Drop the value at `slot_idx` by shifting everything above it down by
    /// one slot. Used to remove the callee/receiver value from in front of
    /// its already-on-stack arguments, so the arguments end up occupying
    /// exactly `slot_idx..` — the callee's locals window.
    fn removeSlot(self: *VM, slot_idx: usize) void {
        var i = slot_idx;
        while (i + 1 < self.stack.len()) : (i += 1) {
            self.stack.items.items[i] = self.stack.items.items[i + 1];
        }
        self.stack.items.shrinkRetainingCapacity(self.stack.len() - 1);
    }

    /// Invoke a resolved bytecode `UserFunction` whose `argc` arguments
    /// already sit on the operand stack directly above `slot_idx` (which
    /// itself holds the callee/receiver value being replaced). Binds the
    /// arguments to the callee's parameters, opens its locals window in
    /// place of the removed slot, saves the caller's resume point, and
    /// jumps `ip` to the callee's bytecode. `block` (if any) becomes the
    /// new frame's block, available there to `yield`.
    ///
    /// A method with only required positional parameters takes its
    /// arguments as they are, after an exact arity check. Any other
    /// parameter list goes through `bindArguments`.
    fn invokeBytecodeMethod(self: *VM, func: *value.UserFunction, argc: usize, slot_idx: usize, self_value: Value, block: ?*value.Closure) Error!void {
        if (func.accessor != .none) return self.invokeAccessor(func, argc, slot_idx, self_value);
        const start = func.bytecode_start orelse return error.TypeMismatch;
        const simple = args_mod.isSimple(func.params);
        if (simple and func.params.len != argc) return self.arityError(func.params, slot_idx + 1, argc);

        self.removeSlot(slot_idx);
        const missing_args = if (simple) 0 else try self.bindArguments(func.params, slot_idx, argc, block);
        const caller_idx = self.frames.items.len - 1;
        self.frames.items[caller_idx].ip = self.ip;
        try self.pushFrameAt(self.allocator, slot_idx, func, block, self_value);
        const frame = &self.frames.items[caller_idx + 1];
        frame.missing_args = missing_args;
        frame.call_ip = self.callSite();
        // The block was written in the calling frame: `yield` runs it there.
        if (block != null) frame.block_env = caller_idx;
        self.ip = start;
    }

    /// Run an `attr_*` method: the getter replaces the call with the
    /// instance variable, the setter stores its argument and evaluates to it.
    fn invokeAccessor(self: *VM, func: *value.UserFunction, argc: usize, slot_idx: usize, self_value: Value) Error!void {
        const expected: usize = if (func.accessor == .setter) 1 else 0;
        if (argc != expected) return self.failFmt(error.ArityMismatch, "wrong number of arguments (given {d}, expected {d})", .{ argc, expected });
        const obj = switch (self_value) {
            .object => |o| o,
            else => return error.TypeMismatch,
        };
        var result: Value = undefined;
        if (func.accessor == .setter) {
            result = self.stack.items.items[slot_idx + 1];
            obj.ivars.put(self.allocator, func.accessor_ivar, result) catch return error.OutOfMemory;
        } else {
            result = obj.ivars.get(func.accessor_ivar) orelse Value{ .nil = {} };
        }
        self.stack.items.shrinkRetainingCapacity(slot_idx);
        try self.stack.push(self.allocator, result);
    }

    /// `attr_reader`/`attr_writer`/`attr_accessor` in a class body: install
    /// a getter and/or setter for each Symbol or String argument. The call
    /// evaluates to `nil`.
    fn execAttr(self: *VM, class: *value.Class, method_name: []const u8, receiver_idx: usize, argc: usize) Error!void {
        const reader = !std.mem.eql(u8, method_name, "attr_writer");
        const writer = !std.mem.eql(u8, method_name, "attr_reader");
        for (self.stack.items.items[receiver_idx + 1 ..][0..argc]) |arg| {
            const name = switch (arg) {
                .symbol, .string => |text| text,
                else => return self.failFmt(error.TypeMismatch, "{s} is not a symbol nor a string", .{@tagName(arg)}),
            };
            const ivar = try self.internString(std.fmt.allocPrint(self.allocator, "@{s}", .{name}) catch return error.OutOfMemory);
            if (reader) try self.installAccessor(class, name, ivar, .getter);
            if (writer) {
                const setter = try self.internString(std.fmt.allocPrint(self.allocator, "{s}=", .{name}) catch return error.OutOfMemory);
                try self.installAccessor(class, setter, ivar, .setter);
            }
        }
        self.inline_caches.clearRetainingCapacity();
        self.stack.items.shrinkRetainingCapacity(receiver_idx);
        try self.stack.push(self.allocator, .{ .nil = {} });
    }

    fn installAccessor(self: *VM, class: *value.Class, name: []const u8, ivar: []const u8, kind: @TypeOf(@as(value.UserFunction, undefined).accessor)) Error!void {
        const func = self.allocator.create(value.UserFunction) catch return error.OutOfMemory;
        func.* = .{
            .name = try self.internString(name),
            .params = &.{},
            .body = undefined,
            .owner = class,
            .accessor = kind,
            .accessor_ivar = ivar,
        };
        class.installMethod(self.allocator, &class.methods, func.name, func) catch return error.OutOfMemory;
    }

    /// The `ArgumentError` for the `argc` arguments at `args_idx..` on the
    /// stack not fitting `params` (see `args.arityMessage`).
    fn arityError(self: *VM, params: []const ast.ParameterNode, args_idx: usize, argc: usize) Error {
        const args = self.stack.items.items[args_idx .. args_idx + argc];
        const buf = args_mod.arityMessage(self.allocator, params, args) catch return error.OutOfMemory;
        defer self.allocator.free(buf);
        return self.fail(error.ArityMismatch, try self.internString(buf));
    }

    /// Replace the `argc` arguments at `args_idx..` on the stack with one
    /// value per parameter of `params`, in order, as `args.bind` lays them
    /// out. Returns the mask of defaulted parameters the call didn't supply.
    fn bindArguments(self: *VM, params: []const ast.ParameterNode, args_idx: usize, argc: usize, block: ?*value.Closure) Error!u64 {
        var buffer: [16]Value = undefined;
        const out = if (params.len <= buffer.len)
            buffer[0..params.len]
        else
            self.allocator.alloc(Value, params.len) catch return error.OutOfMemory;
        defer if (params.len > buffer.len) self.allocator.free(out);

        const args = self.stack.items.items[args_idx .. args_idx + argc];
        const missing = args_mod.bind(self.allocator, params, args, block, out) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ArityMismatch => self.arityError(params, args_idx, argc),
            error.MissingKeyword => error.MissingKeyword,
            error.UnknownKeyword => error.UnknownKeyword,
            error.TooManyParameters => error.TooManyParameters,
        };
        self.stack.items.shrinkRetainingCapacity(args_idx);
        for (out) |v| try self.stack.push(self.allocator, v);
        return missing;
    }

    /// Execute `call_method name_idx argc`: dispatch a method call by name
    /// on the receiver sitting below its `argc` arguments.
    ///
    /// `puts`/`print` are handled as builtins regardless of receiver. For an
    /// `.object` receiver, resolution walks the receiver's class, its
    /// included modules, and the superclass chain (`findInstanceMethod`).
    /// For a `.class` receiver, resolution walks singleton methods up the
    /// superclass chain (`findSingletonMethod`) — i.e. class methods. If no
    /// method is found, `method_missing` is looked up the same way and
    /// invoked with the missing method's name prepended (as a symbol) to
    /// the original arguments; if that's not defined either, reports
    /// `error.UnknownMethod`. Any other receiver type (still Week 11 scope
    /// for built-in-type methods) reports `InvalidOpcode`.
    ///
    /// Real (non-builtin, non-`method_missing`) resolution is backed by a
    /// per-call-site `InlineCache` (see `inline_cache.zig`): `call_site` is
    /// this instruction's bytecode offset, captured before its operands
    /// are consumed, which stays fixed for the lifetime of `chunk` and so
    /// uniquely identifies this `call_method` among every other one. A
    /// cache hit on the receiver's class skips `findInstanceMethod`/
    /// `findSingletonMethod` entirely; a miss falls through to the full
    /// walk and then records the result for next time.
    ///
    /// `call_method_block` (`has_block`) is the same, with a block on top
    /// of the stack above the arguments: it's popped first and passed to
    /// whichever user method the call resolves to (builtins ignore it).
    fn execCallMethod(self: *VM, has_block: bool) Error!void {
        const call_site = self.ip;
        if (self.bridge != null) try vm_bridge.runPendingTraps(self);
        const name_idx = self.readPool();
        const argc_operand = self.readByte();
        var argc: usize = argc_operand & ~instructions.IMPLICIT_SELF;
        if (self.spread_argc) |spread| {
            argc = spread;
            self.spread_argc = null;
        }
        const implicit = argc_operand & instructions.IMPLICIT_SELF != 0;
        const method_name = self.chunk.constants.get(name_idx).symbol;

        var block: ?*value.Closure = null;
        if (has_block) {
            block = switch (try self.stack.pop()) {
                .closure => |c| c,
                else => return error.TypeMismatch,
            };
        }

        if (self.stack.len() < argc + 1) return error.StackUnderflow;
        const receiver_idx = self.stack.len() - argc - 1;
        const receiver = self.stack.items.items[receiver_idx];

        // Kernel output, shared with the tree-walker (`builtins/kernel.zig`).
        const is_puts = std.mem.eql(u8, method_name, "puts");
        const is_p = std.mem.eql(u8, method_name, "p") or std.mem.eql(u8, method_name, "pp");
        if (is_puts or is_p or std.mem.eql(u8, method_name, "print")) {
            const args = self.stack.items.items[receiver_idx + 1 ..];
            var cx: VMContext = .{ .allocator = self.allocator, .writer = self.writer, .vm = self, .block_env = null };
            const result = if (is_p) try builtins.kernel.p(&cx, args) else try builtins.kernel.puts(&cx, args, is_puts);
            self.stack.items.shrinkRetainingCapacity(receiver_idx);
            try self.stack.push(self.allocator, result);
            return;
        }

        // `at_exit { ... }`.
        if (implicit and block != null and std.mem.eql(u8, method_name, "at_exit") and self.objectMethod("at_exit") == null) {
            try self.at_exit_blocks.append(self.allocator, block.?);
            self.stack.items.shrinkRetainingCapacity(receiver_idx);
            try self.stack.push(self.allocator, .{ .closure = block.? });
            return;
        }

        // `require`, `require_relative` and `load` (`Kernel` methods).
        if (implicit) if (self.loadKind(method_name)) |kind| return self.execLoad(kind, receiver_idx, argc);

        // `caller`/`caller_locations`, from anywhere (`Kernel` methods).
        const is_caller = std.mem.eql(u8, method_name, "caller");
        if (implicit and (is_caller or std.mem.eql(u8, method_name, "caller_locations"))) {
            const result = try self.execCaller(receiver_idx + 1, argc, !is_caller);
            self.stack.items.shrinkRetainingCapacity(receiver_idx);
            try self.stack.push(self.allocator, result);
            return;
        }

        // `Thread`, `Mutex`, `Queue`, `ConditionVariable`, `Fiber` and
        // `Ractor` (`vm_threads.zig`), and `Kernel#sleep`.
        if (try vm_threads.call(self, receiver, method_name, receiver_idx, block, implicit)) return;

        // `ClassName.new(args)`: a builtin, like `puts`/`print` above —
        // this ISA slice doesn't support a user `def self.new` override.
        // Allocates an instance and, if the class chain defines
        // `initialize`, runs it with the call's arguments; that frame is
        // marked `return_self` so the call evaluates to the instance, not
        // to `initialize`'s result. Without an `initialize`, `new` takes no
        // arguments.
        if (receiver == .class and std.mem.eql(u8, method_name, "new")) {
            if (receiver.class.is_module) return self.noMethod(method_name, receiver, implicit);
            // `Regexp.new`, `Time.new`, `Hash.new`, `Set.new`, ...: the
            // tree-walker's (see `vm_bridge.zig`).
            if (receiver.class.is_builtin and !self.isExceptionClass(receiver.class) and !std.mem.eql(u8, receiver.class.name, "Object")) {
                if (try vm_bridge.call(self, receiver, method_name, receiver_idx, argc, block)) return;
            }
            // A class of a native extension, or one inheriting from it, with
            // no `initialize` of its own: the tree-walker builds the object.
            if (self.bridge) |bridge| if (bridge.env.root().native_extensions.items.len != 0 and findInstanceMethod(receiver.class, "initialize") == null) {
                if (try vm_bridge.call(self, receiver, method_name, receiver_idx, argc, block)) return;
            };
            const obj = try self.allocateObject(receiver.class);
            const obj_value: Value = .{ .object = obj };
            self.stack.items.items[receiver_idx] = obj_value;
            if (findInstanceMethod(receiver.class, "initialize")) |init_fn| {
                try self.invokeBytecodeMethod(init_fn, argc, receiver_idx, obj_value, block);
                self.frames.items[self.frames.items.len - 1].return_self = true;
                return;
            }
            // `SomeError.new("message")`, as `Exception#initialize` does.
            if (argc == 1 and self.isExceptionClass(receiver.class)) {
                const message = self.stack.items.items[receiver_idx + 1];
                obj.ivars.put(self.allocator, "@message", message) catch return error.OutOfMemory;
                self.stack.items.shrinkRetainingCapacity(receiver_idx + 1);
                return;
            }
            if (argc != 0) return self.failFmt(error.ArityMismatch, "wrong number of arguments (given {d}, expected 0)", .{argc});
            return;
        }

        if (receiver == .class and implicit) {
            if (std.mem.eql(u8, method_name, "attr_reader") or std.mem.eql(u8, method_name, "attr_writer") or std.mem.eql(u8, method_name, "attr_accessor"))
                return self.execAttr(receiver.class, method_name, receiver_idx, argc);
        }

        if (try vm_json.call(self, receiver, method_name, receiver_idx)) return;

        // `include Mod, ...` inside a class body: mixes each module into
        // the receiver class. Ruby includes the arguments last-to-first, so
        // the first-listed module ends up searched first.
        if (receiver == .class and std.mem.eql(u8, method_name, "include")) {
            const target = receiver.class;
            var i = argc;
            while (i > 0) {
                i -= 1;
                const mod = switch (self.stack.items.items[receiver_idx + 1 + i]) {
                    .class => |c| c,
                    else => return error.TypeMismatch,
                };
                if (!mod.is_module) return error.TypeMismatch;
                const already = for (target.included_modules.items) |m| {
                    if (m == mod) break true;
                } else false;
                if (!already) target.included_modules.append(self.allocator, mod) catch return error.OutOfMemory;
            }
            self.inline_caches.clearRetainingCapacity();
            self.stack.items.shrinkRetainingCapacity(receiver_idx + 1);
            return;
        }

        // `obj.instance_variable_get(:@name)`: a builtin available on any
        // `.object` receiver, matching Ruby's `Object#instance_variable_get`.
        // An unset ivar reads as `nil`, matching `get_ivar`.
        if (receiver == .object and std.mem.eql(u8, method_name, "instance_variable_get")) {
            if (argc != 1) return error.ArityMismatch;
            const name = switch (self.stack.items.items[receiver_idx + 1]) {
                .symbol => |s| s,
                else => return error.TypeMismatch,
            };
            const val = receiver.object.ivars.get(name) orelse Value{ .nil = {} };
            self.stack.items.shrinkRetainingCapacity(receiver_idx);
            try self.stack.push(self.allocator, val);
            return;
        }

        // `blk.call(args)` (also `blk.(args)`, `blk.yield(args)`,
        // `blk[args]`) on a block taken with a `&blk` parameter.
        if (receiver == .closure and (std.mem.eql(u8, method_name, "call") or std.mem.eql(u8, method_name, "()") or
            std.mem.eql(u8, method_name, "yield") or std.mem.eql(u8, method_name, "[]")))
        {
            self.removeSlot(receiver_idx);
            try self.invokeBlock(receiver.closure, self.blockEnvOf(receiver.closure), receiver_idx);
            return;
        }

        // `eval`, `local_variables`, `instance_eval` and `class_eval` of a
        // string, which the compiler told the variables in scope, unless
        // the program defines a method of that name.
        if (self.scope_hint_ip == self.inst_ip and !has_block and !self.hasUserMethod(receiver, method_name)) {
            if (try self.execScoped(receiver, method_name, receiver_idx, argc, implicit)) return;
        }

        if (try self.callSharedBuiltin(call_site, receiver, method_name, receiver_idx, block)) return;
        if (try self.execCollectionBuiltin(receiver, method_name, receiver_idx, has_block)) return;

        // `pattern === value` (what `case`/`when` tests), unless the
        // receiver's class defines its own. A Range's is handled above.
        if (argc == 1 and !has_block and std.mem.eql(u8, method_name, "===")) {
            const user_defined = switch (receiver) {
                // A Regexp, Date, ... answers `===` itself (see `vm_bridge.zig`).
                .object => |o| findInstanceMethod(o.class, "===") != null or o.class.is_builtin,
                .class => |c| findSingletonMethod(c, "===") != null,
                else => false,
            };
            if (!user_defined) {
                const item = self.stack.items.items[receiver_idx + 1];
                const result = try self.caseEquals(receiver, item);
                self.stack.items.shrinkRetainingCapacity(receiver_idx);
                try self.stack.push(self.allocator, .{ .boolean = result });
                return;
            }
        }

        const class_obj: *value.Class = switch (receiver) {
            .object => |obj| if (obj.singleton_class) |sc| (if (sc.methods.count() > 0) sc else obj.class) else obj.class,
            .class => |cls| cls,
            else => {
                // The tree-walker's built-ins: the methods of Array, Hash,
                // String, ... and the `Kernel` functions.
                if (implicit and kernel_functions.has(method_name)) {
                    try self.beforeExit(method_name);
                    if (try vm_bridge.call(self, null, method_name, receiver_idx, argc, block)) return;
                }
                if (!implicit or receiver != .nil) {
                    if (try vm_bridge.call(self, receiver, method_name, receiver_idx, argc, block)) return;
                }
                // A method defined in the value's built-in class (a reopened
                // `Integer`, `Array`, ...) or in `Object`/`Kernel`, which
                // every value is an instance of; that includes the
                // top-level `def`s.
                const func = self.builtinValueMethod(receiver, method_name, implicit) orelse return self.noMethod(method_name, receiver, implicit);
                try self.checkVisible(func, receiver, implicit);
                try self.invokeBytecodeMethod(func, argc, receiver_idx, receiver, block);
                return;
            },
        };

        const cache_gop = self.inline_caches.getOrPut(self.allocator, call_site) catch return error.OutOfMemory;
        if (!cache_gop.found_existing) cache_gop.value_ptr.* = .{};
        const cache = cache_gop.value_ptr;

        const found: ?*value.UserFunction = cache.lookup(class_obj) orelse (switch (receiver) {
            .object => findInstanceMethod(class_obj, method_name),
            .class => findSingletonMethod(class_obj, method_name) orelse self.objectMethod(method_name),
            else => unreachable,
        });

        if (found) |func| {
            try self.checkVisible(func, receiver, implicit);
            cache.insert(class_obj, func);
            try self.invokeBytecodeMethod(func, argc, receiver_idx, receiver, block);
            return;
        }

        // `Exception#message`/`#to_s`, `#full_message` and `#backtrace`,
        // unless a user method overrides them, as the tree-walker answers
        // them (`evalObjectBuiltin`).
        if (receiver == .object and self.isExceptionClass(class_obj)) {
            if (try self.exceptionMethod(receiver, method_name, argc)) |result| {
                self.stack.items.shrinkRetainingCapacity(receiver_idx);
                try self.stack.push(self.allocator, result);
                return;
            }
        }
        if (receiver == .object and class_obj.is_builtin and std.mem.eql(u8, class_obj.name, "Thread::Backtrace::Location")) {
            if (locationMethod(receiver.object, method_name, argc)) |result| {
                self.stack.items.shrinkRetainingCapacity(receiver_idx);
                try self.stack.push(self.allocator, result);
                return;
            }
        }

        if (receiver == .object and !implicit) {
            const args = self.stack.items.items[receiver_idx + 1 .. receiver_idx + 1 + argc];
            if (try self.comparableApply(receiver, method_name, args)) |result| {
                self.stack.items.shrinkRetainingCapacity(receiver_idx);
                try self.stack.push(self.allocator, result);
                return;
            }
        }

        if (implicit and kernel_functions.has(method_name)) {
            try self.beforeExit(method_name);
            if (try vm_bridge.call(self, null, method_name, receiver_idx, argc, block)) return;
        }
        if (try vm_bridge.call(self, receiver, method_name, receiver_idx, argc, block)) return;

        const missing: *value.UserFunction = (switch (receiver) {
            .object => findInstanceMethod(class_obj, "method_missing"),
            .class => findSingletonMethod(class_obj, "method_missing"),
            else => unreachable,
        }) orelse return self.noMethod(method_name, receiver, implicit);

        self.stack.items.insert(self.allocator, receiver_idx + 1, .{ .symbol = method_name }) catch return error.OutOfMemory;
        try self.invokeBytecodeMethod(missing, argc + 1, receiver_idx, receiver, block);
    }

    /// `exception.method_name` with `argc` arguments for the built-in
    /// `Exception` methods, or `null` if it isn't one:
    ///
    /// - `message`/`to_s`: the message given to `raise`/`new`, or else the
    ///   class name.
    /// - `full_message` (its `highlight:`/`order:` options change nothing):
    ///   the report `fola run` prints for it uncaught.
    /// - `backtrace`: where it was raised (see `backtrace`), or `nil` if it
    ///   hasn't been.
    fn exceptionMethod(self: *VM, exception: Value, method_name: []const u8, argc: usize) Error!?Value {
        const obj = exception.object;
        if (argc == 0 and (std.mem.eql(u8, method_name, "message") or std.mem.eql(u8, method_name, "to_s"))) {
            return obj.ivars.get("@message") orelse Value{ .string = obj.class.name };
        }
        if (argc == 0 and std.mem.eql(u8, method_name, "backtrace")) {
            return obj.ivars.get("@backtrace") orelse Value{ .nil = {} };
        }
        if (argc <= 1 and std.mem.eql(u8, method_name, "full_message")) {
            const buf = exceptions.fullMessage(self.allocator, self.program_name orelse self.chunk.file, exception) catch return error.OutOfMemory;
            defer self.allocator.free(buf);
            return .{ .string = try self.internString(buf) };
        }
        return null;
    }

    /// Execute `invoke_super argc flags` (see `instructions.zig`).
    ///
    /// The running method is the current frame's function, or, in a block,
    /// that of the frame the block was written in (following `env_frame`).
    /// Its defining class is `UserFunction.owner`, which `define_method`
    /// records when it installs the method: each `def` compiles to its own
    /// function, installed in exactly one class or module.
    fn execInvokeSuper(self: *VM) Error!void {
        var argc: usize = self.readByte();
        const flags = self.readByte();

        var block: ?*value.Closure = null;
        if (flags & instructions.SUPER_HAS_BLOCK != 0) {
            block = switch (try self.stack.pop()) {
                .closure => |c| c,
                else => return error.TypeMismatch,
            };
        }

        const method_frame = try self.methodFrame();
        const func = method_frame.function orelse return self.raiseNamed("RuntimeError", "super called outside of method");
        const self_value = method_frame.self;
        // A top-level method's `self` is the top-level object.
        const named: exceptions.Receiver = if (self_value == .nil or self.isMainValue(self_value)) .main else .{ .value = self_value };
        const owner = func.owner orelse return self.failFmt(error.UnknownMethod, "super: no superclass method '{s}' for {f}", .{ func.name, named });
        // Without a block of its own, `super` passes on the method's.
        if (block == null) block = method_frame.block;

        const parent: *value.UserFunction = (if (func.kind == .singleton)
            if (owner.superclass) |sc| findSingletonMethod(sc, func.name) else null
        else switch (self_value) {
            .object => |o| findMethodAfter(o.class, owner, func.name),
            .class => |c| findMethodAfter(c, owner, func.name),
            else => null,
        }) orelse return self.failFmt(error.UnknownMethod, "super: no superclass method '{s}' for {f}", .{ func.name, named });

        if (self.stack.len() < argc + 1) return error.StackUnderflow;
        const receiver_idx = self.stack.len() - argc - 1;
        if (flags & instructions.SUPER_FORWARD != 0) {
            argc = try self.pushCurrentArguments(func.params, method_frame.bp);
        }
        try self.invokeBytecodeMethod(parent, argc, receiver_idx, self_value, block);
    }

    /// The frame of the method whose code is running: the current frame,
    /// or for a block, the frame it was written in (one `env_frame` hop
    /// per level of nesting).
    fn methodFrame(self: *const VM) Error!CallFrame {
        if (self.frames.items.len == 0) return error.NoActiveFrame;
        var scope: Scope = .{ .own = self.frames.items.len - 1 };
        var frame = self.scopeFrame(scope) orelse return error.NoActiveFrame;
        while (frame.closure != null) {
            scope = self.scopeParent(scope) orelse return error.UnknownMethod;
            frame = self.scopeFrame(scope) orelse return error.NoActiveFrame;
        }
        return frame;
    }

    /// A frame in the chain of scopes a block was written in: one of the
    /// running thread's frames, or a frame of the thread that started this
    /// one (see `frame.Env`).
    const Scope = union(enum) { own: usize, captured: *Env };

    fn scopeFrame(self: *const VM, scope: Scope) ?CallFrame {
        return switch (scope) {
            .own => |i| if (i < self.frames.items.len) self.frames.items[i] else null,
            .captured => |env| env.frame,
        };
    }

    /// The scope the block running in `scope` was written in, if it's a
    /// block that knows.
    fn scopeParent(self: *const VM, scope: Scope) ?Scope {
        switch (scope) {
            .own => {
                const frame = self.scopeFrame(scope) orelse return null;
                if (frame.captured_env) |env| return .{ .captured = env };
                if (frame.env_frame) |index| return .{ .own = index };
                return null;
            },
            .captured => |env| return if (env.parent) |parent| .{ .captured = parent } else null,
        }
    }

    /// Push the arguments a bare `super` passes: the current values of the
    /// parameters `params`, whose slots start at `bp` (as `bindArguments`
    /// laid them out). Positionals as they are, a `*rest` Array's elements
    /// spread out, and the keywords and a `**kwrest` Hash's entries
    /// gathered into one Hash at the end (left out if empty). Returns how
    /// many values were pushed.
    fn pushCurrentArguments(self: *VM, params: []const ast.ParameterNode, bp: usize) Error!usize {
        var count: usize = 0;
        var keywords: ?*value.Hash = null;
        for (params, 0..) |p, i| {
            const v = self.stack.items.items[bp + i];
            switch (p.kind) {
                .positional => {
                    try self.stack.push(self.allocator, v);
                    count += 1;
                },
                .rest => if (v == .array) for (v.array.items) |item| {
                    try self.stack.push(self.allocator, item);
                    count += 1;
                },
                .keyword, .keyword_rest => {
                    const table = keywords orelse blk: {
                        const t = hash_mod.create(self.allocator) catch return error.OutOfMemory;
                        keywords = t;
                        break :blk t;
                    };
                    if (p.kind == .keyword) {
                        _ = hash_mod.set(table, self.allocator, .{ .symbol = p.name }, v) catch |err| return mapHashError(err);
                    } else if (v == .hash) {
                        hash_mod.mergeInPlace(table, self.allocator, v.hash) catch |err| return mapHashError(err);
                    }
                },
                .block => {},
            }
        }
        if (keywords) |table| if (hash_mod.length(table) > 0) {
            try self.stack.push(self.allocator, .{ .hash = table });
            count += 1;
        };
        return count;
    }

    /// The first definition of `name` after `owner` in `class_obj`'s
    /// lookup order (the order `findInstanceMethod` searches), as the
    /// tree-walker's `findMethodAfter` finds it.
    fn findMethodAfter(class_obj: *value.Class, owner: *value.Class, name: []const u8) ?*value.UserFunction {
        var found_owner = false;
        return findMethodAfterWalk(class_obj, owner, name, &found_owner);
    }

    fn findMethodAfterWalk(current: *value.Class, owner: *value.Class, name: []const u8, found_owner: *bool) ?*value.UserFunction {
        if (found_owner.*) {
            if (current.methods.get(name)) |func| return func;
        } else if (current == owner) found_owner.* = true;
        var i = current.included_modules.items.len;
        while (i > 0) {
            i -= 1;
            if (findMethodAfterWalk(current.included_modules.items[i], owner, name, found_owner)) |func| return func;
        }
        if (current.superclass) |superclass| return findMethodAfterWalk(superclass, owner, name, found_owner);
        return null;
    }

    /// Execute `define_class name_idx has_superclass` (`is_module == false`)
    /// or `define_module name_idx` (`is_module == true`): push the named
    /// class/module, creating and registering it as a constant the first
    /// time and reopening it after that.
    fn execDefineClass(self: *VM, is_module: bool) Error!void {
        if (self.scheduler != null and vm_threads.isolated(self)) return vm_threads.isolation(self, "Ractors cannot define or reopen classes and modules");
        const name = self.chunk.constants.get(self.readPool()).symbol;
        var superclass: ?*value.Class = null;
        if (!is_module and self.readByte() != 0) {
            superclass = switch (try self.stack.pop()) {
                .class => |c| if (c.is_module) return error.TypeMismatch else c,
                else => return error.TypeMismatch,
            };
        }

        // Only the enclosing body's own constant reopens: `class Foo` inside
        // `module M` defines `M::Foo` even if there's a top-level `Foo`.
        const cref = self.lexicalClass();
        const found = if (cref) |c| c.constants.get(name) else try self.lookupConstant(name);
        if (found) |existing| {
            const cls = switch (existing) {
                .class => |c| c,
                else => return error.TypeMismatch,
            };
            if (cls.is_module != is_module) return error.TypeMismatch;
            if (superclass) |sc| if (cls.superclass != sc) return error.SuperclassMismatch;
            try self.stack.push(self.allocator, existing);
            return;
        }

        // A class without a superclass inherits from `Object`.
        if (!is_module and superclass == null) superclass = try self.builtinClass("Object");
        self.classes.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
        const table = if (cref) |c| &c.constants else &self.named_constants;
        table.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
        const cls = self.allocator.create(value.Class) catch return error.OutOfMemory;
        cls.* = .{ .name = name, .is_module = is_module, .superclass = superclass, .lexical_parent = cref };
        self.classes.appendAssumeCapacity(cls);
        const cls_value: Value = .{ .class = cls };
        table.putAssumeCapacity(name, cls_value);
        // The tree-walker's built-ins find a class by its name (a native
        // extension raising `CustomError`).
        if (cref == null) if (self.bridge) |bridge| bridge.env.constants.put(self.allocator, name, cls_value) catch return error.OutOfMemory;
        try self.stack.push(self.allocator, cls_value);
    }

    /// Execute `exec_class_body func_idx`: run a class/module body (a
    /// zero-argument function) with the class/module on top of the stack
    /// as `self`. The class's stack slot becomes the body's locals window,
    /// just as a receiver's does for `call_method`.
    fn execClassBody(self: *VM) Error!void {
        const func = switch (self.chunk.constants.get(self.readPool())) {
            .function => |f| f,
            else => return error.TypeMismatch,
        };
        if (self.stack.len() == 0) return error.StackUnderflow;
        const slot_idx = self.stack.len() - 1;
        const cls = self.stack.items.items[slot_idx];
        if (cls != .class) return error.TypeMismatch;
        // The body's lexical class (see `lexicalClass`).
        func.owner = cls.class;
        try self.invokeBytecodeMethod(func, 0, slot_idx, cls, null);
    }

    /// Execute `define_method func_idx singleton`: install a compiled
    /// method on the current `self` (see `instructions.zig`). Clears every
    /// inline cache, since a new or redefined method can change what any
    /// call site resolves to.
    fn execDefineMethod(self: *VM) Error!void {
        if (self.scheduler != null and vm_threads.isolated(self)) return vm_threads.isolation(self, "Ractors cannot change shared classes");
        const func = switch (self.chunk.constants.get(self.readPool())) {
            .function => |f| f,
            else => return error.TypeMismatch,
        };
        const singleton = self.readByte() != 0;
        // Which table `super` continues the lookup in (see `execInvokeSuper`).
        func.kind = if (singleton) .singleton else .instance;
        const self_value = self.currentFrame().?.self;
        const table = switch (self_value) {
            .class => |c| blk: {
                // The method's lexical class, for the constants and class
                // variables its body reads (see `lexicalClass`).
                func.owner = c;
                break :blk if (singleton) &c.singleton_methods else &c.methods;
            },
            // A `def` at the top level defines a private method on
            // `Object`, where every object finds it. (`def self.foo`
            // defines it public, which is as near as this gets to a
            // singleton method of `main`.)
            .nil => blk: {
                func.private = !singleton;
                break :blk &(try self.builtinClass("Object")).methods;
            },
            .object => |o| blk: {
                if (!isMainObject(o)) return error.TypeMismatch;
                func.private = !singleton;
                break :blk &(try self.builtinClass("Object")).methods;
            },
            else => return error.TypeMismatch,
        };
        table.put(self.allocator, func.name, func) catch return error.OutOfMemory;
        self.inline_caches.clearRetainingCapacity();
    }

    /// Execute `define_singleton_on func_idx`: pop the receiver of a
    /// `def obj.name` and install the method as its singleton method.
    fn execDefineSingletonOn(self: *VM) Error!void {
        if (self.scheduler != null and vm_threads.isolated(self)) return vm_threads.isolation(self, "Ractors cannot change shared classes");
        const func = switch (self.chunk.constants.get(self.readPool())) {
            .function => |f| f,
            else => return error.TypeMismatch,
        };
        const target = try self.stack.pop();
        switch (target) {
            .class => |c| {
                func.kind = .singleton;
                func.owner = c;
                c.singleton_methods.put(self.allocator, func.name, func) catch return error.OutOfMemory;
            },
            .object => |o| {
                const sc = o.singleton_class orelse blk: {
                    self.classes.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
                    const sc = self.allocator.create(value.Class) catch return error.OutOfMemory;
                    sc.* = .{ .name = o.class.name, .superclass = o.class };
                    self.classes.appendAssumeCapacity(sc);
                    o.singleton_class = sc;
                    break :blk sc;
                };
                func.kind = .instance;
                func.owner = sc;
                sc.methods.put(self.allocator, func.name, func) catch return error.OutOfMemory;
            },
            else => return error.TypeMismatch,
        }
        self.inline_caches.clearRetainingCapacity();
    }

    /// Execute `push_global name_idx`: push global `name_idx`'s value, or
    /// `nil` if it was never assigned. `$0`/`$PROGRAM_NAME` read
    /// `program_name` instead.
    fn execPushGlobal(self: *VM) Error!void {
        if (self.scheduler != null and vm_threads.isolated(self)) return vm_threads.isolation(self, "global variables are not available inside a Ractor");
        const name = self.chunk.constants.get(self.readPool()).symbol;
        const v: Value = if (isProgramNameGlobal(name))
            if (self.program_name) |p| .{ .string = p } else .{ .nil = {} }
        else if (std.mem.eql(u8, name, "$LOAD_PATH") or std.mem.eql(u8, name, "$:") or std.mem.eql(u8, name, "$-I"))
            .{ .array = try self.loadPathArray() }
        else if (std.mem.eql(u8, name, "$LOADED_FEATURES") or std.mem.eql(u8, name, "$\""))
            .{ .array = try self.loadedFeaturesArray() }
        else if (std.mem.eql(u8, name, "$SAFE"))
            .{ .integer = if (self.bridge) |b| b.env.security.policy.safe_level else 0 }
        else
            self.globals.get(name) orelse .{ .nil = {} };
        try self.stack.push(self.allocator, v);
    }

    /// Execute `set_global name_idx`: pop the top of the operand stack and
    /// store it into global `name_idx`.
    fn execSetGlobal(self: *VM) Error!void {
        if (self.scheduler != null and vm_threads.isolated(self)) return vm_threads.isolation(self, "global variables are not available inside a Ractor");
        const name = self.chunk.constants.get(self.readPool()).symbol;
        const v = try self.stack.pop();
        self.globals.put(self.allocator, name, v) catch return error.OutOfMemory;
    }

    fn isProgramNameGlobal(name: []const u8) bool {
        return std.mem.eql(u8, name, "$0") or std.mem.eql(u8, name, "$PROGRAM_NAME");
    }

    /// The class or module whose body the running code was written in
    /// (Ruby's "cref"; see `instructions.zig`'s "-- Constants & Class
    /// Variables --"): the owner of the running method or class body
    /// (set by `define_method` and `exec_class_body`). A block uses the
    /// frame it was written in. `null` at the top level and in top-level
    /// methods.
    fn lexicalClass(self: *const VM) ?*value.Class {
        if (self.frames.items.len == 0) return null;
        var scope: Scope = .{ .own = self.frames.items.len - 1 };
        while (true) {
            const frame = self.scopeFrame(scope) orelse return null;
            if (frame.closure != null) {
                // Continue from the block's defining frame, if known; else
                // from the frame below (the one that ran it).
                scope = self.scopeParent(scope) orelse switch (scope) {
                    .own => |i| if (i > 0) Scope{ .own = i - 1 } else return null,
                    .captured => return null,
                };
                continue;
            }
            const func = frame.function orelse return null;
            return func.owner;
        }
    }

    /// Execute `push_constant name_idx`: the lexical scopes and the
    /// lexical class's ancestors (`Class.lookupConstant`), then the top
    /// level and core classes.
    fn execPushConstant(self: *VM) Error!void {
        const name = self.chunk.constants.get(self.readPool()).symbol;
        const v = (if (self.lexicalClass()) |cref| cref.lookupConstant(name) else null) orelse
            try self.lookupConstant(name) orelse return self.failFmt(error.UndefinedConstant, "uninitialized constant {s}", .{name});
        try self.stack.push(self.allocator, v);
    }

    /// Execute `set_constant name_idx`.
    fn execSetConstant(self: *VM) Error!void {
        const name = self.chunk.constants.get(self.readPool()).symbol;
        const v = try self.stack.pop();
        // `K = Class.new` names the anonymous class after its first constant.
        if (v == .class and v.class.name.len == 0) v.class.name = name;
        const table = if (self.lexicalClass()) |cref| &cref.constants else &self.named_constants;
        table.put(self.allocator, name, v) catch return error.OutOfMemory;
    }

    /// Execute `push_scoped_constant name_idx` (`Parent::Name`).
    fn execPushScopedConstant(self: *VM) Error!void {
        const name = self.chunk.constants.get(self.readPool()).symbol;
        const parent = switch (try self.stack.pop()) {
            .class => |c| c,
            else => return error.TypeMismatch,
        };
        const v = parent.scopedConstant(name) orelse if (self.isObjectClass(parent))
            try self.lookupConstant(name) orelse return self.failFmt(error.UndefinedConstant, "uninitialized constant {s}", .{name})
        else
            try vm_bridge.scopedConstant(self, parent, name) orelse return self.failFmt(error.UndefinedConstant, "uninitialized constant {s}::{s}", .{ parent.name, name });
        try self.stack.push(self.allocator, v);
    }

    /// Whether `cls` is the core `Object` class, which holds the top-level
    /// constants (`::Name`).
    fn isObjectClass(self: *const VM, cls: *value.Class) bool {
        const object = self.named_constants.get("Object") orelse return false;
        return object == .class and object.class == cls;
    }

    /// The lexical class a class variable access uses, or `null` after
    /// raising `RuntimeError` for one at the top level, as Ruby does.
    fn classVariableScope(self: *VM) Error!?*value.Class {
        if (self.lexicalClass()) |cref| return cref;
        try self.raiseNamed("RuntimeError", "class variable access from toplevel");
        return null;
    }

    /// Execute `push_class_var name_idx`.
    fn execPushClassVar(self: *VM) Error!void {
        const name = self.chunk.constants.get(self.readPool()).symbol;
        const cref = try self.classVariableScope() orelse return;
        if (cref.classVariableOwner(name)) |owner| {
            try self.stack.push(self.allocator, owner.class_variables.get(name).?);
            return;
        }
        const buf = std.fmt.allocPrint(self.allocator, "uninitialized class variable {s} in {s}", .{ name, cref.name }) catch return error.OutOfMemory;
        defer self.allocator.free(buf);
        try self.raiseNamed("NameError", try self.internString(buf));
    }

    /// Execute `set_class_var name_idx`.
    fn execSetClassVar(self: *VM) Error!void {
        const name = self.chunk.constants.get(self.readPool()).symbol;
        const v = try self.stack.pop();
        const cref = try self.classVariableScope() orelse return;
        const owner = cref.classVariableOwner(name) orelse cref;
        owner.class_variables.put(self.allocator, name, v) catch return error.OutOfMemory;
    }

    /// Execute `yield argc`: invoke the current call's block with `argc`
    /// arguments already sitting on top of the operand stack.
    ///
    /// Unlike `call`/`call_method`, there's no callee/receiver slot to
    /// remove first — the args already sit exactly where the block's
    /// locals window (`0..argc-1`) needs to start. Like a Ruby block, it's
    /// lenient about arity: missing arguments read as `nil` and extra ones
    /// are dropped.
    ///
    /// A block passed by a call (see `invokeBytecodeMethod`) runs in the
    /// scope it was written in: it takes `self`, and the block a `yield`
    /// inside it reaches, from the frame that created it (`block_env`),
    /// and records that frame as its `env_frame` for `push_upvalue`. A
    /// block on a frame built directly with `pushFrame` has no such frame,
    /// so it inherits `self` from the yielding frame and keeps itself as
    /// the block.
    fn execYield(self: *VM) Error!void {
        const argc: usize = self.readByte();
        if (self.stack.len() < argc) return error.StackUnderflow;
        const frame = self.currentFrame().?;
        const block = frame.block orelse return error.NoBlockGiven;
        try self.invokeBlock(block, frame.block_env, self.stack.len() - argc);
    }

    /// The frame `block` was written in, for running it outside a `yield`
    /// (`blk.call`): the `block_env` of the innermost frame holding it as
    /// its block. `null` if no frame does, e.g. once the method it was
    /// passed to has returned.
    pub fn blockEnvOf(self: *const VM, block: *value.Closure) ?usize {
        var i = self.frames.items.len;
        while (i > 0) {
            i -= 1;
            const frame = self.frames.items[i];
            if (frame.block == block and frame.block_env != null) return frame.block_env;
        }
        return null;
    }

    /// Run `block` with the arguments sitting at `args_idx..` on top of the
    /// stack, in the scope of frame `block_env` (see `execYield`).
    fn invokeBlock(self: *VM, block: *value.Closure, block_env: ?usize, args_idx: usize) Error!void {
        return self.invokeBlockIn(block, block_env, null, args_idx);
    }

    /// `invokeBlock` for a block written in `env`, a frame of the thread
    /// that started this one, rather than in a frame of the running thread
    /// (`null`): the body of a new thread, fiber or Ractor. Such a block
    /// takes the `self` of that frame and reaches its locals, but not its
    /// block.
    pub fn invokeBlockIn(self: *VM, block: *value.Closure, block_env: ?usize, env: ?*Env, args_idx: usize) Error!void {
        const argc = self.stack.len() - args_idx;
        const frame = self.currentFrame().?;
        const start = block.bytecode_start orelse return error.TypeMismatch;

        var new_frame: CallFrame = .{ .closure = block, .bp = args_idx, .block = block, .self = frame.self, .call_ip = self.callSite() };
        if (env) |captured| {
            new_frame.self = captured.frame.self;
            new_frame.block = null;
            new_frame.captured_env = captured;
        } else if (block_env) |env_idx| {
            const outer = self.frames.items[env_idx];
            new_frame.self = outer.self;
            new_frame.block = outer.block;
            new_frame.block_env = outer.block_env;
            new_frame.env_frame = env_idx;
        }
        if (self.eval_self) |eval_self| {
            new_frame.self = eval_self;
            self.eval_self = null;
        }

        const params = block.params.len;
        if (argc > params) {
            self.stack.items.shrinkRetainingCapacity(args_idx + params);
        } else {
            for (argc..params) |_| try self.stack.push(self.allocator, .{ .nil = {} });
        }

        self.frames.items[self.frames.items.len - 1].ip = self.ip;
        self.frames.append(self.allocator, new_frame) catch return error.OutOfMemory;
        self.ip = start;
    }

    /// Where local `slot` lives, in the scope `depth` block levels out from
    /// the current block frame, following each frame's `env_frame` (or, for
    /// the body of a thread, its `captured_env`); `null` if that slot was
    /// never written.
    fn upvalueRef(self: *VM, depth: u8, slot: u16) Error!?*Value {
        if (self.frames.items.len == 0) return error.NoActiveFrame;
        var scope: Scope = .{ .own = self.frames.items.len - 1 };
        for (0..depth) |_| {
            scope = self.scopeParent(scope) orelse {
                if (self.scheduler != null and vm_threads.isolated(self)) return vm_threads.isolation(self, "can not isolate a Proc because it accesses outer variables");
                return error.NoActiveFrame;
            };
        }
        switch (scope) {
            .own => |i| {
                if (i >= self.frames.items.len) return error.NoActiveFrame;
                const index = self.frames.items[i].bp + slot;
                return if (index < self.stack.len()) &self.stack.items.items[index] else null;
            },
            .captured => |env| return envSlot(env, slot),
        }
    }

    /// Local `slot` of the frame `env` stands for.
    fn envSlot(env: *Env, slot: u16) ?*Value {
        if (env.state) |ptr| {
            const state: *ThreadState = @ptrCast(@alignCast(ptr));
            if (env.index >= state.frames.items.len) return null;
            const index = state.frames.items[env.index].bp + slot;
            return if (index < state.stack.len()) &state.stack.items.items[index] else null;
        }
        return if (slot < env.locals.len) &env.locals[slot] else null;
    }

    /// Execute `push_upvalue depth slot`.
    fn execPushUpvalue(self: *VM) Error!void {
        const depth = self.readByte();
        const ref = try self.upvalueRef(depth, self.readU16());
        try self.stack.push(self.allocator, if (ref) |r| r.* else .{ .nil = {} });
    }

    /// Execute `set_upvalue depth slot`. The enclosing scope declared the
    /// local before the block was written, so its slot already exists.
    fn execSetUpvalue(self: *VM) Error!void {
        const depth = self.readByte();
        const ref = try self.upvalueRef(depth, self.readU16());
        const v = try self.stack.pop();
        (ref orelse return error.StackUnderflow).* = v;
    }

    /// Execute `build_array count`.
    fn execBuildArray(self: *VM) Error!void {
        const count = self.readU16();
        if (self.stack.len() < count) return error.StackUnderflow;
        const start = self.stack.len() - count;
        const list = array_mod.copy(self.allocator, self.stack.items.items[start..]) catch return error.OutOfMemory;
        self.stack.items.shrinkRetainingCapacity(start);
        try self.stack.push(self.allocator, .{ .array = list });
    }

    /// `pattern === item` for a pattern without its own `===`, as the
    /// tree-walker's `caseEquals`: a class or module matches its instances
    /// (and those of its subclasses and including classes), anything else
    /// what it `==`s.
    fn caseEquals(self: *VM, pattern: Value, item: Value) Error!bool {
        const target = switch (pattern) {
            .class => |c| c,
            else => return pattern.equals(item),
        };
        const own: *value.Class = switch (item) {
            .object => |o| o.class,
            else => blk: {
                const name = item.typeName();
                for (builtin_classes) |entry| {
                    if (std.mem.eql(u8, entry.name, name)) break :blk try self.builtinClass(name);
                }
                break :blk try self.builtinClass("Object");
            },
        };
        return classIsA(own, target);
    }

    /// Whether `class` is `target`, or inherits from or includes it.
    fn classIsA(class: *value.Class, target: *value.Class) bool {
        if (class == target) return true;
        for (class.included_modules.items) |m| {
            if (classIsA(m, target)) return true;
        }
        return if (class.superclass) |sc| classIsA(sc, target) else false;
    }

    /// Execute `destructure lefts has_rest rights` (see `instructions.zig`).
    fn execDestructure(self: *VM) Error!void {
        const lefts: usize = self.readByte();
        const has_rest = self.readByte() != 0;
        const rights: usize = self.readByte();
        // Kept on the stack until the rest Array is made.
        const val = try self.stack.peek();
        const single = [_]Value{val};
        const items: []const Value = if (val == .array) val.array.items else &single;
        const split = array_mod.splitForTargets(items.len, lefts, rights);
        var rest: ?*value.Array = null;
        if (has_rest) {
            const list = array_mod.copy(self.allocator, items[split.rest_start..split.rest_end]) catch return error.OutOfMemory;
            rest = list;
        }
        _ = try self.stack.pop();
        const nil: Value = .{ .nil = {} };
        var j = rights;
        while (j > 0) {
            j -= 1;
            const i = split.rest_end + j;
            try self.stack.push(self.allocator, if (i < items.len) items[i] else nil);
        }
        if (rest) |list| try self.stack.push(self.allocator, .{ .array = list });
        var i = lefts;
        while (i > 0) {
            i -= 1;
            try self.stack.push(self.allocator, if (i < items.len) items[i] else nil);
        }
    }

    /// Execute `deconstruct` (`keys == false`) or `deconstruct_keys`
    /// (`keys == true`; see `instructions.zig`). An object's
    /// `deconstruct`/`deconstruct_keys` is invoked like a `call_method`, so
    /// its result lands in the value's slot when it returns.
    fn execDeconstruct(self: *VM, keys: bool) Error!void {
        const argc: usize = @intFromBool(keys);
        if (self.stack.len() < argc + 1) return error.StackUnderflow;
        const receiver_idx = self.stack.len() - argc - 1;
        const subject = self.stack.items.items[receiver_idx];
        const own = if (keys) subject == .hash else subject == .array;
        if (!own) {
            if (subject == .object) {
                const name = if (keys) "deconstruct_keys" else "deconstruct";
                if (findInstanceMethod(subject.object.class, name)) |func| {
                    return self.invokeBytecodeMethod(func, argc, receiver_idx, subject, null);
                }
            }
        }
        self.stack.items.shrinkRetainingCapacity(receiver_idx);
        try self.stack.push(self.allocator, if (own) subject else .{ .nil = {} });
    }

    /// Execute `match_length count flags` (see `instructions.zig`).
    fn execMatchLength(self: *VM) Error!void {
        const count: usize = self.readU16();
        const flags = self.readByte();
        const at_least = flags & 1 != 0;
        const want_hash = flags & 2 != 0;
        const len: usize = switch (try self.stack.peek()) {
            .nil => return self.stack.push(self.allocator, .{ .boolean = false }),
            .array => |list| if (!want_hash) list.items.len else null,
            .hash => |table| if (want_hash) table.entries.count() else null,
            else => null,
        } orelse return self.raiseNamed("TypeError", if (want_hash) "deconstruct_keys must return Hash" else "deconstruct must return Array");
        try self.stack.push(self.allocator, .{ .boolean = if (at_least) len >= count else len == count });
    }

    /// Execute `match_key` (see `instructions.zig`).
    fn execMatchKey(self: *VM) Error!void {
        const key = try self.stack.pop();
        const table = switch (try self.stack.peek()) {
            .hash => |t| t,
            else => return error.TypeMismatch,
        };
        if (hash_mod.get(table, self.allocator, key) catch |err| return mapHashError(err)) |found| {
            try self.stack.push(self.allocator, found);
            try self.stack.push(self.allocator, .{ .boolean = true });
        } else {
            try self.stack.push(self.allocator, .{ .boolean = false });
        }
    }

    /// Execute `hash_except` (see `instructions.zig`).
    fn execHashExcept(self: *VM) Error!void {
        const keys = switch (try self.stack.pop()) {
            .array => |list| list.items,
            else => return error.TypeMismatch,
        };
        const table = switch (try self.stack.peek()) {
            .hash => |t| t,
            else => return error.TypeMismatch,
        };
        const rest = hash_mod.without(self.allocator, table, keys) catch |err| return mapHashError(err);
        try self.stack.push(self.allocator, .{ .hash = rest });
    }

    /// Execute `slice_array` (see `instructions.zig`).
    fn execSliceArray(self: *VM) Error!void {
        const drop_end = try intArg(try self.stack.pop());
        const start = try intArg(try self.stack.pop());
        const items = switch (try self.stack.pop()) {
            .array => |list| list.items,
            else => return error.TypeMismatch,
        };
        const len: i64 = @intCast(items.len);
        const from: usize = @intCast(std.math.clamp(start, 0, len));
        const to: usize = @intCast(std.math.clamp(len - drop_end, @as(i64, @intCast(from)), len));
        const list = array_mod.copy(self.allocator, items[from..to]) catch return error.OutOfMemory;
        try self.stack.push(self.allocator, .{ .array = list });
    }

    /// Execute `build_hash count`.
    fn execBuildHash(self: *VM) Error!void {
        const count = self.readU16();
        if (self.stack.len() < @as(usize, count) * 2) return error.StackUnderflow;
        const start = self.stack.len() - @as(usize, count) * 2;
        const table = hash_mod.create(self.allocator) catch return error.OutOfMemory;
        const pairs = self.stack.items.items[start..];
        var i: usize = 0;
        while (i < pairs.len) : (i += 2) {
            _ = hash_mod.set(table, self.allocator, pairs[i], pairs[i + 1]) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.TypeMismatch,
            };
        }
        self.stack.items.shrinkRetainingCapacity(start);
        try self.stack.push(self.allocator, .{ .hash = table });
    }

    /// Execute `build_range exclusive`: pop `end` and `start` and push a
    /// new Range of them, as the tree-walker's `evalRange` does.
    fn execBuildRange(self: *VM) Error!void {
        const exclusive = self.readByte() != 0;
        const finish = try self.stack.pop();
        const start = try self.stack.pop();
        if (start != .integer and start != .nil) return error.TypeMismatch;
        const end: ?i64 = switch (finish) {
            .integer => |v| v,
            .float => |v| if (std.math.isInf(v) and v > 0) null else return error.TypeMismatch,
            else => return error.TypeMismatch,
        };
        const obj = try self.allocateObject(try self.builtinClass("Range"));
        obj.native_range = .{ .start = if (start == .integer) start.integer else null, .end = end, .inclusive = !exclusive };
        try self.stack.push(self.allocator, .{ .object = obj });
    }

    /// Execute `append_splat`: pop a value and spread it into the Array
    /// beneath it, following the tree-walker's `appendSplat` (`eval.zig`).
    fn execAppendSplat(self: *VM) Error!void {
        const val = try self.stack.pop();
        const list = switch (try self.stack.peek()) {
            .array => |l| l,
            else => return error.TypeMismatch,
        };
        switch (val) {
            .array => |items| list.appendSlice(self.allocator, items.items) catch return error.OutOfMemory,
            .hash => |table| {
                list.ensureUnusedCapacity(self.allocator, table.entries.count()) catch return error.OutOfMemory;
                for (table.entries.keys(), table.entries.values()) |encoded, item| {
                    const pair = array_mod.copy(self.allocator, &.{ hash_mod.decodeKey(encoded), item }) catch return error.OutOfMemory;
                    list.appendAssumeCapacity(.{ .array = pair });
                }
            },
            .nil => {},
            .object => |o| if (o.native_range) |range| {
                if (range.end == null or range.start == null) return self.raiseNamed("RangeError", endless_to_a_message);
                try appendRangeItems(self.allocator, list, range);
            } else list.append(self.allocator, val) catch return error.OutOfMemory,
            else => list.append(self.allocator, val) catch return error.OutOfMemory,
        }
    }

    const endless_to_a_message = "cannot convert endless range to an array";

    /// Append the Integers of finite `range` to `list`.
    fn appendRangeItems(allocator: std.mem.Allocator, list: *value.Array, range: value.Range) Error!void {
        const count = rangeCount(range).?;
        const len = std.math.cast(usize, count) orelse return error.OutOfMemory;
        list.ensureUnusedCapacity(allocator, len) catch return error.OutOfMemory;
        var i: i128 = 0;
        while (i < count) : (i += 1) list.appendAssumeCapacity(.{ .integer = @intCast(range.start.? + i) });
    }

    /// How many Integers `range` holds, or `null` when it's endless.
    fn rangeCount(range: value.Range) ?i128 {
        const end = range.end orelse return null;
        const start = range.start orelse return null;
        return @max(0, @as(i128, end) - start + @intFromBool(range.inclusive));
    }

    /// Raise a new instance of builtin exception class `class_name` with
    /// `message`, as a Ruby exception that `rescue` can catch (unlike a
    /// Zig error such as `error.TypeMismatch`).
    fn raiseNamed(self: *VM, class_name: []const u8, message: []const u8) Error!void {
        const exc = try self.newException(try self.builtinClass(class_name), .{ .string = message });
        try self.stack.push(self.allocator, exc);
        try self.execRaise();
    }

    /// The Integer argument of an index method, as the tree-walker's
    /// `evalInt`.
    fn intArg(v: Value) Error!i64 {
        return switch (v) {
            .integer => |i| i,
            else => error.TypeMismatch,
        };
    }

    fn mapHashError(err: hash_mod.Error) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TypeMismatch => error.TypeMismatch,
            error.ArgumentError => error.ArgumentError,
            error.IndexError, error.KeyError => error.IndexError,
        };
    }

    /// Call the built-in `method_name` of a core receiver (an Integer,
    /// Float, Symbol, ...; see `builtins.zig`), shared with the
    /// tree-walker, replacing the receiver and arguments on the stack with
    /// its result. Returns `false` if there is no such built-in.
    ///
    /// Each call site caches the built-in it found and the kind of
    /// receiver it was for, so a call site that keeps seeing the same kind
    /// skips the lookup by name.
    fn callSharedBuiltin(self: *VM, call_site: usize, receiver: Value, method_name: []const u8, receiver_idx: usize, block: ?*value.Closure) Error!bool {
        const kind = builtins.kindOf(receiver) orelse return false;
        const gop = self.builtin_caches.getOrPut(self.allocator, call_site) catch return error.OutOfMemory;
        const method = if (gop.found_existing and gop.value_ptr.kind == kind) gop.value_ptr.method else blk: {
            const found = builtins.find(VMContext, kind, method_name) orelse {
                _ = self.builtin_caches.remove(call_site);
                return false;
            };
            gop.value_ptr.* = .{ .kind = kind, .method = found };
            break :blk found;
        };

        // The arguments stay on the stack, where the collector sees them,
        // but a block the built-in runs pushes onto the stack too, which
        // may move it: the built-in gets a copy.
        var buffer: [256]Value = undefined;
        const on_stack = self.stack.items.items[receiver_idx + 1 ..];
        const args = buffer[0..on_stack.len];
        @memcpy(args, on_stack);

        var cx: VMContext = .{
            .allocator = self.allocator,
            .writer = self.writer,
            .vm = self,
            .block_env = if (block) |blk| self.blockEnvOf(blk) orelse self.frames.items.len - 1 else null,
        };
        const result = try method(&cx, receiver, args, block);
        self.stack.items.shrinkRetainingCapacity(receiver_idx);
        try self.stack.push(self.allocator, result);
        return true;
    }

    /// Run `block` with `args` from Zig code (a built-in's `each`, `map`,
    /// `times`, ...), in the scope of frame `block_env` as `yield` would,
    /// and return its value. The block runs in a nested dispatch loop that
    /// returns when the block does (see `execute`).
    pub fn callBlock(self: *VM, block: *value.Closure, block_env: ?usize, args: []const Value) Error!Value {
        return self.callBlockIn(block, block_env, null, args);
    }

    /// Call the method `name` the program defines on `receiver` (an
    /// object) from Zig, with `args`, returning its value; `null` if
    /// there is none. A method called from a built-in runs in a nested
    /// dispatch loop, as a block does (see `callBlock`).
    pub fn callMethodNamed(self: *VM, receiver: Value, name: []const u8, args: []const Value) Error!?Value {
        const func = switch (receiver) {
            .object => |o| findInstanceMethod(o.class, name),
            else => null,
        } orelse return null;
        if (func.bytecode_start == null and func.accessor == .none) return null;
        return try self.callFunction(func, receiver, args, null);
    }

    /// Call `func` on `receiver` from Zig, with `args` and `block`.
    pub fn callFunction(self: *VM, func: *value.UserFunction, receiver: Value, args: []const Value, block: ?*value.Closure) Error!Value {
        if (exceptions.stackExhausted()) return error.SystemStackError;
        const depth = self.frames.items.len;
        const saved_floor = self.floor;
        const saved_ip = self.ip;
        const saved_inst_ip = self.inst_ip;
        defer self.inst_ip = saved_inst_ip;
        self.floor = depth;
        defer self.floor = saved_floor;
        const slot_idx = self.stack.len();
        try self.stack.push(self.allocator, receiver);
        for (args) |arg| try self.stack.push(self.allocator, arg);
        try self.invokeBytecodeMethod(func, args.len, slot_idx, receiver, block);
        if (func.accessor != .none) {
            self.ip = saved_ip;
            return try self.stack.pop();
        }
        const result = try self.execute(depth);
        self.ip = saved_ip;
        return result;
    }

    /// `callBlock` for a block written in another thread's frame (see
    /// `invokeBlockIn`).
    pub fn callBlockIn(self: *VM, block: *value.Closure, block_env: ?usize, env: ?*Env, args: []const Value) Error!Value {
        // Each nested loop recurses in Zig: stop before the native stack
        // runs out.
        if (exceptions.stackExhausted()) return error.SystemStackError;
        const depth = self.frames.items.len;
        const saved_floor = self.floor;
        const saved_ip = self.ip;
        // The built-in's own call, which the block's frame records as its
        // call site, and which a failure after the block returns is in.
        const saved_inst_ip = self.inst_ip;
        defer self.inst_ip = saved_inst_ip;
        self.floor = depth;
        defer self.floor = saved_floor;
        const args_idx = self.stack.len();
        for (args) |arg| try self.stack.push(self.allocator, arg);
        try self.invokeBlockIn(block, block_env, env, args_idx);
        const result = try self.execute(depth);
        self.ip = saved_ip;
        return result;
    }

    /// The builtin methods `call_method` answers on Arrays, Hashes,
    /// Strings and Ranges, each following the tree-walker (`evalArrayCall`,
    /// `evalHashCall`, `evalStringCall`, `evalRangeCall` in `eval.zig`):
    /// `[]` and `[]=` on the first three, and on a Range `begin`/`first`,
    /// `end`, `exclude_end?`, `size`/`count`, `to_a`/`entries`,
    /// `include?`/`member?`/`cover?`/`===` and `to_s`/`inspect`. Returns
    /// `false`, leaving the stack alone, if `method_name` isn't one of
    /// them; otherwise replaces the receiver and arguments with the result.
    fn execCollectionBuiltin(self: *VM, receiver: Value, method_name: []const u8, receiver_idx: usize, has_block: bool) Error!bool {
        const args = self.stack.items.items[receiver_idx + 1 ..];
        const is_read = std.mem.eql(u8, method_name, "[]");
        const is_write = std.mem.eql(u8, method_name, "[]=");
        // `size`/`length` and `to_a` on an Array or Hash, which a compiled
        // `for` loop walks with (the rest of their methods are #216's).
        if (args.len == 0 and !has_block and (receiver == .array or receiver == .hash)) {
            const is_size = std.mem.eql(u8, method_name, "size") or std.mem.eql(u8, method_name, "length");
            const result: ?Value = if (is_size) switch (receiver) {
                .array => |list| Value{ .integer = @intCast(list.items.len) },
                .hash => |table| Value{ .integer = @intCast(table.entries.count()) },
                else => unreachable,
            } else if (std.mem.eql(u8, method_name, "to_a")) switch (receiver) {
                .array => receiver,
                .hash => |table| blk: {
                    const pairs = hash_mod.toArray(self.allocator, table) catch return error.OutOfMemory;
                    break :blk Value{ .array = pairs };
                },
                else => unreachable,
            } else null;
            if (result) |r| {
                self.stack.items.shrinkRetainingCapacity(receiver_idx);
                try self.stack.push(self.allocator, r);
                return true;
            }
        }
        // Ranges, strings and floats as indexes (`a[1..2]`, `s["x"]`) and
        // `a[start, len]` on an Array are the tree-walker's.
        if (is_read and (receiver == .array or receiver == .string)) {
            for (args) |arg| if (arg != .integer) return false;
            if (receiver == .array and args.len == 2) return false;
        }
        const result: Value = switch (receiver) {
            .array => |list| if (is_read) blk: {
                if (args.len != 1) return error.ArgumentError;
                break :blk array_mod.at(list.items, try intArg(args[0]));
            } else if (is_write) blk: {
                if (args.len != 2) return error.ArgumentError;
                break :blk array_mod.set(list, self.allocator, try intArg(args[0]), args[1]) catch |err| return mapStringError(err);
            } else return false,
            .hash => |table| if (is_read) blk: {
                if (args.len != 1) return error.ArgumentError;
                const found = hash_mod.get(table, self.allocator, args[0]) catch |err| return mapHashError(err);
                break :blk found orelse .{ .nil = {} };
            } else if (is_write) blk: {
                if (args.len != 2) return error.ArgumentError;
                break :blk hash_mod.set(table, self.allocator, args[0], args[1]) catch |err| return mapHashError(err);
            } else return false,
            .string => |s| if (is_read) switch (args.len) {
                1 => if (string.charAt(s, try intArg(args[0]))) |ch| Value{ .string = ch } else Value{ .nil = {} },
                2 => if (string.slice(s, try intArg(args[0]), try intArg(args[1]))) |region| Value{ .string = region } else Value{ .nil = {} },
                else => return error.ArgumentError,
            } else if (is_write) blk: {
                // `s[i] = v` / `s[start, len] = v`: strings are immutable,
                // so, as on the tree-walker, the rebuilt string is
                // discarded (after checking the index) and the expression
                // is the assigned value.
                if (args.len != 2 and args.len != 3) return error.ArgumentError;
                const start = try intArg(args[0]);
                const count: i64 = if (args.len == 3) try intArg(args[1]) else 1;
                const replacement = args[args.len - 1];
                if (replacement != .string) return error.TypeMismatch;
                const buf = string.sliceSet(self.allocator, s, start, count, replacement.string) catch |err| return mapStringError(err);
                self.allocator.free(buf);
                break :blk replacement;
            } else return false,
            .object => |o| blk: {
                const range = o.native_range orelse return false;
                if (args.len == 0 and range.end == null and
                    (std.mem.eql(u8, method_name, "to_a") or std.mem.eql(u8, method_name, "entries")))
                {
                    try self.raiseNamed("RangeError", endless_to_a_message);
                    return true;
                }
                break :blk try self.rangeMethod(range, method_name, args, has_block) orelse return false;
            },
            else => return false,
        };
        self.stack.items.shrinkRetainingCapacity(receiver_idx);
        try self.stack.push(self.allocator, result);
        return true;
    }

    /// A Range builtin's result (see `execCollectionBuiltin`), or `null`
    /// if `method_name` isn't one. The caller has already raised for
    /// `to_a` on an endless range.
    fn rangeMethod(self: *VM, range: value.Range, method_name: []const u8, args: []const Value, has_block: bool) Error!?Value {
        const m = method_name;
        const no_args = args.len == 0;
        const eql = std.mem.eql;
        if (no_args and (eql(u8, m, "begin") or (eql(u8, m, "first") and !has_block))) return if (range.start) |s| .{ .integer = s } else .{ .nil = {} };
        if (no_args and eql(u8, m, "end")) return if (range.end) |end| .{ .integer = end } else .{ .nil = {} };
        if (no_args and eql(u8, m, "exclude_end?")) return .{ .boolean = !range.inclusive };
        if (no_args and !has_block and (eql(u8, m, "size") or eql(u8, m, "count"))) {
            const count = rangeCount(range) orelse return .{ .float = std.math.inf(f64) };
            return .{ .integer = std.math.cast(i64, count) orelse return error.TypeMismatch };
        }
        if (no_args and (eql(u8, m, "to_a") or eql(u8, m, "entries"))) {
            const list = array_mod.create(self.allocator) catch return error.OutOfMemory;
            try appendRangeItems(self.allocator, list, range);
            return .{ .array = list };
        }
        if (eql(u8, m, "include?") or eql(u8, m, "member?") or eql(u8, m, "cover?") or eql(u8, m, "===")) {
            if (args.len != 1) return error.ArgumentError;
            return .{ .boolean = rangeCovers(range, args[0]) };
        }
        if (no_args and (eql(u8, m, "to_s") or eql(u8, m, "inspect"))) {
            var out: std.Io.Writer.Allocating = .init(self.allocator);
            defer out.deinit();
            writeRange(&out.writer, range) catch return error.OutOfMemory;
            return .{ .string = try self.internString(out.written()) };
        }
        return null;
    }

    /// Whether `v` lies within `range`'s bounds (Integers and Floats), as
    /// the tree-walker's `rangeCovers`.
    fn rangeCovers(range: value.Range, v: Value) bool {
        const x: f64 = switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
            else => return false,
        };
        if (range.start) |s| if (x < @as(f64, @floatFromInt(s))) return false;
        const end: f64 = @floatFromInt(range.end orelse return true);
        return if (range.inclusive) x <= end else x < end;
    }

    const writeRange = builtins.format.writeRange;

    /// Execute `match_exception`: pop a class and test the exception left
    /// beneath it against it (see `instructions.zig`).
    fn execMatchException(self: *VM) Error!void {
        const class = switch (try self.stack.pop()) {
            .class => |c| c,
            else => return error.TypeMismatch,
        };
        const exc = try self.stack.peek();
        const matches = exc == .object and exceptionMatches(exc, class);
        try self.stack.push(self.allocator, .{ .boolean = matches });
    }

    /// Execute `build_exception argc`: turn a `raise` call's arguments into
    /// the exception object to raise (see `instructions.zig`).
    fn execBuildException(self: *VM) Error!void {
        const argc = self.readByte();
        const exc: Value = switch (argc) {
            0 => if (self.current_exception != .nil)
                self.current_exception
            else
                try self.newException(try self.builtinClass("RuntimeError"), .{ .string = "unhandled exception" }),
            1 => switch (try self.stack.pop()) {
                .string => |msg| try self.newException(try self.builtinClass("RuntimeError"), .{ .string = msg }),
                .class => |c| if (self.isExceptionClass(c))
                    try self.newException(c, .{ .string = c.name })
                else
                    return error.TypeMismatch,
                .object => |o| if (self.isExceptionClass(o.class)) Value{ .object = o } else return error.TypeMismatch,
                else => return error.TypeMismatch,
            },
            2 => blk: {
                const message = try self.stack.pop();
                if (message != .string) return error.TypeMismatch;
                const class = switch (try self.stack.pop()) {
                    .class => |c| c,
                    else => return error.TypeMismatch,
                };
                if (!self.isExceptionClass(class)) return error.TypeMismatch;
                break :blk try self.newException(class, message);
            },
            else => return error.ArityMismatch,
        };
        try self.stack.push(self.allocator, exc);
    }

    /// A new instance of exception class `class` with `@message` set.
    pub fn newException(self: *VM, class: *value.Class, message: Value) Error!Value {
        const obj = try self.allocateObject(class);
        obj.ivars.put(self.allocator, "@message", message) catch return error.OutOfMemory;
        return .{ .object = obj };
    }

    /// Whether `class` is `Exception` or inherits from it.
    fn isExceptionClass(self: *const VM, class: *value.Class) bool {
        const exception = switch (self.named_constants.get("Exception") orelse return false) {
            .class => |c| c,
            else => return false,
        };
        return exceptionMatches(.{ .class = class }, exception);
    }

    /// A core class or module (see `builtin_classes`).
    const BuiltinClass = struct {
        name: []const u8,
        superclass: ?[]const u8 = "Object",
        is_module: bool = false,
    };

    /// Core classes and modules the VM creates on first reference, each
    /// listed after its superclass, matching the tree-walker's hierarchy
    /// (`eval.zig`'s `getBuiltinClass`).
    const builtin_classes = [_]BuiltinClass{
        .{ .name = "Object", .superclass = null },
        // Mixed into `Object` (see `builtinClass`), so a method defined in
        // `module Kernel` reaches every value.
        .{ .name = "Kernel", .superclass = null, .is_module = true },
        .{ .name = "Module" },
        .{ .name = "Class" },
        .{ .name = "Numeric" },
        .{ .name = "Integer", .superclass = "Numeric" },
        .{ .name = "Float", .superclass = "Numeric" },
        .{ .name = "String" },
        .{ .name = "Symbol" },
        .{ .name = "Array" },
        .{ .name = "Hash" },
        .{ .name = "Range" },
        .{ .name = "NilClass" },
        .{ .name = "Proc" },
        .{ .name = "Math", .superclass = null, .is_module = true },
        .{ .name = "Exception" },
        .{ .name = "SystemExit", .superclass = "Exception" },
        .{ .name = "NoMemoryError", .superclass = "Exception" },
        .{ .name = "SecurityError", .superclass = "Exception" },
        .{ .name = "SystemStackError", .superclass = "Exception" },
        .{ .name = "SignalException", .superclass = "Exception" },
        .{ .name = "Interrupt", .superclass = "SignalException" },
        .{ .name = "ScriptError", .superclass = "Exception" },
        .{ .name = "LoadError", .superclass = "ScriptError" },
        .{ .name = "NotImplementedError", .superclass = "ScriptError" },
        .{ .name = "SyntaxError", .superclass = "ScriptError" },
        .{ .name = "StandardError", .superclass = "Exception" },
        .{ .name = "RuntimeError", .superclass = "StandardError" },
        .{ .name = "FrozenError", .superclass = "RuntimeError" },
        .{ .name = "ArgumentError", .superclass = "StandardError" },
        .{ .name = "TypeError", .superclass = "StandardError" },
        .{ .name = "NameError", .superclass = "StandardError" },
        .{ .name = "NoMethodError", .superclass = "NameError" },
        .{ .name = "ZeroDivisionError", .superclass = "StandardError" },
        .{ .name = "IndexError", .superclass = "StandardError" },
        .{ .name = "KeyError", .superclass = "IndexError" },
        .{ .name = "StopIteration", .superclass = "IndexError" },
        .{ .name = "RangeError", .superclass = "StandardError" },
        .{ .name = "FloatDomainError", .superclass = "RangeError" },
        .{ .name = "IOError", .superclass = "StandardError" },
        .{ .name = "EOFError", .superclass = "IOError" },
        .{ .name = "LocalJumpError", .superclass = "StandardError" },
        .{ .name = "RegexpError", .superclass = "StandardError" },
        .{ .name = "SystemCallError", .superclass = "StandardError" },
        .{ .name = "ThreadError", .superclass = "StandardError" },
        .{ .name = "FiberError", .superclass = "StandardError" },
        .{ .name = "EncodingError", .superclass = "StandardError" },
        .{ .name = "UncaughtThrowError", .superclass = "ArgumentError" },
        .{ .name = "NoMatchingPatternError", .superclass = "StandardError" },
        .{ .name = "NoMatchingPatternKeyError", .superclass = "NoMatchingPatternError" },
        .{ .name = "Thread" },
        .{ .name = "Mutex" },
        .{ .name = "Queue" },
        .{ .name = "SizedQueue", .superclass = "Queue" },
        .{ .name = "ConditionVariable" },
        .{ .name = "Fiber" },
        .{ .name = "Ractor" },
        .{ .name = "Ractor::IsolationError", .superclass = "StandardError" },
        // What `caller_locations` returns. Not reachable as a constant:
        // there's no `Thread` here to look it up in.
        .{ .name = "Thread::Backtrace::Location" },
        // What `break` in a block raises, to the call it ends.
        .{ .name = "BreakSignal", .superclass = null },
        // What `return` in a block raises, to the method it returns from.
        .{ .name = "ReturnSignal", .superclass = null },
        .{ .name = "JSON", .superclass = null, .is_module = true },
        .{ .name = "Benchmark", .superclass = null, .is_module = true },
        .{ .name = "Etc", .superclass = null, .is_module = true },
        .{ .name = "JSON::JSONError", .superclass = "StandardError" },
        .{ .name = "JSON::ParserError", .superclass = "JSON::JSONError" },
        .{ .name = "JSON::NestingError", .superclass = "JSON::ParserError" },
        .{ .name = "JSON::GeneratorError", .superclass = "JSON::JSONError" },
    };

    /// The `Kernel` functions the tree-walker answers that the VM has no
    /// instruction for (see `vm_bridge.zig`).
    const kernel_functions = std.StaticStringMap(void).initComptime(.{
        .{ "format", {} },  .{ "sprintf", {} }, .{ "rand", {} },    .{ "srand", {} },
        .{ "warn", {} },    .{ "exit", {} },    .{ "abort", {} },   .{ "trap", {} },
        .{ "Complex", {} }, .{ "Rational", {} }, .{ "URI", {} },    .{ "Pathname", {} },
        .{ "open", {} },    .{ "exec", {} },
    });

    /// The top-level constant `name`, creating it first if it's one of
    /// `builtin_classes`. `null` if there's no such constant.
    fn lookupConstant(self: *VM, name: []const u8) Error!?Value {
        if (self.named_constants.get(name)) |v| return v;
        for (builtin_classes) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return .{ .class = try self.builtinClass(name) };
        }
        // `ENV`, `ARGV`, `DATA`, and the core classes the tree-walker defines.
        return try vm_bridge.constant(self, name);
    }

    /// Create every core class and put each in `registry` under its name,
    /// so the tree-walker's built-ins use the VM's classes (see
    /// `vm_bridge.zig`).
    pub fn registerBuiltinClasses(self: *VM, registry: *std.StringHashMapUnmanaged(*value.Class)) Error!void {
        for (builtin_classes) |entry| {
            const class = try self.builtinClass(entry.name);
            registry.put(self.allocator, entry.name, class) catch return error.OutOfMemory;
        }
    }

    /// The core class or module `name` (one of `builtin_classes`),
    /// creating it and its superclasses on first use, with its own
    /// constants (`Math::PI`, `Float::INFINITY`, ...).
    pub fn builtinClass(self: *VM, name: []const u8) Error!*value.Class {
        if (self.named_constants.get(name)) |v| switch (v) {
            .class => |c| return c,
            else => return error.TypeMismatch,
        };
        const entry = for (builtin_classes) |e| {
            if (std.mem.eql(u8, e.name, name)) break e;
        } else unreachable;
        const superclass: ?*value.Class = if (entry.superclass) |sc| try self.builtinClass(sc) else null;
        self.classes.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
        self.named_constants.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
        const cls = self.allocator.create(value.Class) catch return error.OutOfMemory;
        cls.* = .{ .name = entry.name, .superclass = superclass, .is_module = entry.is_module, .is_builtin = true };
        self.classes.appendAssumeCapacity(cls);
        self.named_constants.putAssumeCapacity(entry.name, .{ .class = cls });
        const own: []const struct { []const u8, f64 } = if (std.mem.eql(u8, entry.name, "Math"))
            &.{ .{ "PI", std.math.pi }, .{ "E", std.math.e } }
        else if (std.mem.eql(u8, entry.name, "Float"))
            &.{ .{ "INFINITY", std.math.inf(f64) }, .{ "NAN", std.math.nan(f64) } }
        else
            &.{};
        for (own) |c| cls.constants.put(self.allocator, c[0], .{ .float = c[1] }) catch return error.OutOfMemory;
        if (std.mem.eql(u8, entry.name, "Object")) {
            const kernel = try self.builtinClass("Kernel");
            cls.included_modules.append(self.allocator, kernel) catch return error.OutOfMemory;
        }
        // `Thread::Mutex`, `Thread::Queue`, ...
        if (std.mem.eql(u8, entry.name, "Thread")) {
            for ([_][]const u8{ "Mutex", "Queue", "SizedQueue", "ConditionVariable" }) |nested| {
                const nested_class = try self.builtinClass(nested);
                cls.constants.put(self.allocator, nested, .{ .class = nested_class }) catch return error.OutOfMemory;
            }
        }
        // `JSON::ParserError`, ...
        if (std.mem.eql(u8, entry.name, "JSON")) {
            for ([_][]const u8{ "JSONError", "ParserError", "NestingError", "GeneratorError" }) |nested| {
                const full = std.fmt.allocPrint(self.allocator, "JSON::{s}", .{nested}) catch return error.OutOfMemory;
                defer self.allocator.free(full);
                const nested_class = try self.builtinClass(full);
                cls.constants.put(self.allocator, nested, .{ .class = nested_class }) catch return error.OutOfMemory;
            }
        }
        return cls;
    }

    /// Execute `push_handler class_idx handler_ip`: register a new,
    /// innermost exception handler for the protected region that starts
    /// right after this instruction's operands (which is also where
    /// `retry` resumes).
    fn execPushHandler(self: *VM) Error!void {
        const class_idx = self.readPool();
        const handler_ip = self.readU32();
        const class: ?*value.Class = if (class_idx == CATCH_ALL_CLASS) null else if (class_idx == instructions.BREAK_CLASS) try self.builtinClass("BreakSignal") else if (class_idx == instructions.RETURN_CLASS) try self.builtinClass("ReturnSignal") else switch (self.chunk.constants.get(class_idx)) {
            .class => |c| c,
            else => return error.TypeMismatch,
        };
        self.handlers.append(self.allocator, .{
            .class = class,
            .handler_ip = handler_ip,
            .retry_ip = self.ip,
            .stack_len = self.stack.len(),
            .frame_len = self.frames.items.len,
        }) catch return error.OutOfMemory;
    }

    /// Execute `pop_handler`: discard the innermost handler, leaving its
    /// protected region's outer handlers (if any) in place. Used on a
    /// protected region's normal-completion path.
    fn execPopHandler(self: *VM) Error!void {
        _ = self.handlers.pop() orelse return error.HandlerUnderflow;
    }

    /// Execute `raise`: pop the top of stack as the exception value and
    /// unwind to the nearest matching handler (see `instructions.zig`'s
    /// `raise` doc comment for the full search/unwind/dispatch behavior).
    fn execRaise(self: *VM) Error!void {
        const exc = try self.stack.pop();
        const is_break = isJumpSignal(exc);
        // Where it was first raised: re-raising (a bare `raise`, `ensure`
        // passing it on, `raise e` again) keeps that, as in Ruby.
        if (!is_break and exc == .object and exc.object.ivars.get("@backtrace") == null) {
            const trace = try self.backtrace(true, 0, null, false);
            exc.object.ivars.put(self.allocator, "@backtrace", trace) catch return error.OutOfMemory;
        }
        while (self.handlers.pop()) |handler| {
            if (!exceptionMatches(exc, handler.class)) continue;
            // A `break` ends only the call it was written for.
            if (handler.class) |class| if (isJumpClass(class) and breakTarget(exc) != handler.frame_len) continue;
            // The handler belongs to code outside the block a built-in is
            // running: unwind out of the nested dispatch loop first.
            if (handler.frame_len <= self.floor) {
                self.handlers.appendAssumeCapacity(handler);
                self.unwinding = exc;
                return error.Unwind;
            }
            if (self.captures.items.len != 0) try self.detachFrames(handler.frame_len);
            self.stack.items.shrinkRetainingCapacity(handler.stack_len);
            self.frames.shrinkRetainingCapacity(handler.frame_len);
            try self.stack.push(self.allocator, exc);
            // A `break` passing through `rescue` and `ensure` isn't `$!`.
            if (!is_break) {
                self.active_handler = handler;
                self.current_exception = exc;
            }
            self.ip = handler.handler_ip;
            return;
        }
        // A `break` or `return` whose call has returned: a block called
        // after the method it was given to.
        self.uncaught_exception = if (is_break)
            try self.newException(try self.builtinClass("LocalJumpError"), .{ .string = if (exc.object.class.name[0] == 'B') "break from proc-closure" else "unexpected return" })
        else
            exc;
        return error.UncaughtException;
    }

    /// `BreakSignal` and `ReturnSignal`: the classes of what `break` and
    /// `return` in a block raise, which only their own handlers catch.
    fn isJumpClass(class: *value.Class) bool {
        return class.is_builtin and (std.mem.eql(u8, class.name, "BreakSignal") or std.mem.eql(u8, class.name, "ReturnSignal"));
    }

    fn isJumpSignal(exc: Value) bool {
        return exc == .object and isJumpClass(exc.object.class);
    }

    /// The frame count a `BreakSignal` ends the call at (see `execBreakBlock`).
    fn breakTarget(exc: Value) usize {
        return @intCast(exc.object.ivars.get("@target").?.integer);
    }

    /// Execute `break_block`: end the call the running block was passed
    /// to, with the value on top of the stack as its result. The call is
    /// the one in the frame the block was written in (`env_frame`), whose
    /// `push_handler BREAK_CLASS` was registered with that frame on top,
    /// i.e. `env_frame + 1` frames deep.
    fn execBreakBlock(self: *VM) Error!void {
        const result = try self.stack.pop();
        const frame = self.currentFrame() orelse return error.NoActiveFrame;
        const written_in = frame.env_frame orelse return error.TypeMismatch;
        const signal = try self.allocateObject(try self.builtinClass("BreakSignal"));
        signal.ivars.put(self.allocator, "@value", result) catch return error.OutOfMemory;
        signal.ivars.put(self.allocator, "@target", .{ .integer = @intCast(written_in + 1) }) catch return error.OutOfMemory;
        try self.stack.push(self.allocator, .{ .object = signal });
        try self.execRaise();
    }

    /// Execute `return_method`: return the value on top of the stack from
    /// the method the running block was written in, found by following the
    /// block frames' `env_frame`s out to a method frame; the handler its
    /// `push_handler RETURN_CLASS` registered was pushed with that frame on
    /// top.
    fn execReturnMethod(self: *VM) Error!void {
        const result = try self.stack.pop();
        var index = self.frames.items.len -| 1;
        while (self.frames.items[index].closure != null) {
            index = self.frames.items[index].env_frame orelse return error.TypeMismatch;
        }
        const signal = try self.allocateObject(try self.builtinClass("ReturnSignal"));
        signal.ivars.put(self.allocator, "@value", result) catch return error.OutOfMemory;
        signal.ivars.put(self.allocator, "@target", .{ .integer = @intCast(index + 1) }) catch return error.OutOfMemory;
        try self.stack.push(self.allocator, .{ .object = signal });
        try self.execRaise();
    }

    /// Execute `break_value`: the value of the `BreakSignal` on the stack.
    fn execBreakValue(self: *VM) Error!void {
        const signal = try self.stack.pop();
        if (!isJumpSignal(signal)) return error.TypeMismatch;
        try self.stack.push(self.allocator, signal.object.ivars.get("@value") orelse .{ .nil = {} });
    }

    /// Execute `retry`: re-enter the most recently dispatched handler's
    /// protected region from the top, re-registering the handler so its
    /// `rescue` clause still applies to the retried attempt.
    fn execRetry(self: *VM) Error!void {
        const handler = self.active_handler orelse return error.InvalidRetry;
        if (self.captures.items.len != 0) try self.detachFrames(handler.frame_len);
        self.stack.items.shrinkRetainingCapacity(handler.stack_len);
        self.frames.shrinkRetainingCapacity(handler.frame_len);
        self.handlers.append(self.allocator, handler) catch return error.OutOfMemory;
        self.ip = handler.retry_ip;
    }

    /// Whether a raised value matches a handler's class: `handler_class ==
    /// null` (the `ensure`/bare-`rescue` catch-all) always matches;
    /// otherwise the raised value's class (an `.object`'s `class`, or the
    /// `.class` itself if a class was raised directly) or any of its
    /// superclasses must be `handler_class`, matching Ruby's "`rescue X`
    /// also catches subclasses of `X`".
    fn exceptionMatches(exc: Value, handler_class: ?*value.Class) bool {
        const class = handler_class orelse return true;
        var current: ?*value.Class = switch (exc) {
            .object => |o| o.class,
            .class => |c| c,
            else => return false,
        };
        while (current) |cls| {
            if (cls == class) return true;
            current = cls.superclass;
        }
        return false;
    }

    /// `Comparable`'s `==`, `<`, `<=`, `>`, `>=`, `between?` and `clamp` for
    /// an object whose class includes it and defines `<=>` (and not the
    /// method itself); `null` when it doesn't apply.
    fn comparableApply(self: *VM, receiver: Value, method_name: []const u8, stack_args: []const Value) Error!?Value {
        const Op = enum { @"==", @"<", @"<=", @">", @">=", @"between?", clamp };
        const op = std.meta.stringToEnum(Op, method_name) orelse return null;
        const cls = receiver.object.class;
        if (!includesComparable(cls)) return null;
        if (findInstanceMethod(cls, method_name) != null) return null;
        if (findInstanceMethod(cls, "<=>") == null) return null;
        const want: usize = switch (op) {
            .@"between?", .clamp => 2,
            else => 1,
        };
        // Copy: the nested `<=>` calls may reallocate the stack `stack_args` lives on.
        if (stack_args.len > 2) return null;
        var buf: [2]Value = undefined;
        @memcpy(buf[0..stack_args.len], stack_args);
        const args = buf[0..stack_args.len];
        if (args.len != want) return self.failFmt(error.ArityMismatch, "wrong number of arguments (given {d}, expected {d})", .{ args.len, want });
        if (op == .@"==") {
            if (args[0] == .object and args[0].object == receiver.object) return .{ .boolean = true };
            const c = (try self.comparableOrder(receiver, args[0], false)) orelse return Value{ .boolean = false };
            return .{ .boolean = c == 0 };
        }
        if (op == .clamp) _ = try self.comparableOrder(args[0], args[1], true);
        const first = (try self.comparableOrder(receiver, args[0], true)).?;
        switch (op) {
            .@"<" => return .{ .boolean = first < 0 },
            .@"<=" => return .{ .boolean = first <= 0 },
            .@">" => return .{ .boolean = first > 0 },
            .@">=" => return .{ .boolean = first >= 0 },
            .@"between?" => {
                const second = (try self.comparableOrder(receiver, args[1], true)).?;
                return .{ .boolean = first >= 0 and second <= 0 };
            },
            .clamp => {
                if (first < 0) return args[0];
                const second = (try self.comparableOrder(receiver, args[1], true)).?;
                return if (second > 0) args[1] else receiver;
            },
            .@"==" => unreachable,
        }
    }

    /// `a <=> b` as an order, or `null` for nil (a failure when `strict`).
    fn comparableOrder(self: *VM, a: Value, b: Value, strict: bool) Error!?i64 {
        const r = (try self.callMethodNamed(a, "<=>", &.{b})) orelse Value{ .nil = {} };
        switch (r) {
            .integer => |i| return i,
            .float => |f| return if (f < 0) -1 else if (f > 0) @as(i64, 1) else 0,
            else => {
                if (!strict) return null;
                return self.failFmt(error.ArgumentError, "comparison of {s} with {s} failed", .{ a.typeName(), b.typeName() });
            },
        }
    }

    fn includesComparable(class_obj: *value.Class) bool {
        for (class_obj.included_modules.items) |m| {
            if (std.mem.eql(u8, m.name, "Comparable") or includesComparable(m)) return true;
        }
        return if (class_obj.superclass) |sup| includesComparable(sup) else false;
    }

    /// Look up `name` on an instance receiver using Ruby's method resolution
    /// order: the class's own methods first, then its included modules
    /// (most-recently-included first), then its superclass chain.
    fn findInstanceMethod(class_obj: *value.Class, name: []const u8) ?*value.UserFunction {
        if (class_obj.methods.get(name)) |func| return func;
        var i = class_obj.included_modules.items.len;
        while (i > 0) {
            i -= 1;
            if (findInstanceMethod(class_obj.included_modules.items[i], name)) |func| return func;
        }
        return if (class_obj.superclass) |superclass| findInstanceMethod(superclass, name) else null;
    }

    /// Look up `name` as a class/singleton method: `class_obj`'s own
    /// singleton methods first, then each superclass's, up to the root.
    fn findSingletonMethod(class_obj: *value.Class, name: []const u8) ?*value.UserFunction {
        var current: ?*value.Class = class_obj;
        while (current) |cls| {
            if (cls.singleton_methods.get(name)) |func| return func;
            current = cls.superclass;
        }
        return null;
    }

    /// Fast path for `add`/`sub`/`mul` when both operands are Integers and
    /// the result doesn't overflow: overwrites the left operand in place and
    /// drops the right. Returns false (stack untouched) otherwise, so the
    /// caller falls back to the general path (floats, bignums, strings,
    /// overflow promotion).
    inline fn intArith(self: *VM, comptime op: enum { add, sub, mul }) bool {
        const items = self.stack.items.items;
        const n = items.len;
        if (n < 2) return false;
        const a = items[n - 2];
        const b = items[n - 1];
        if (a != .integer or b != .integer) return false;
        const r, const overflow = switch (op) {
            .add => @addWithOverflow(a.integer, b.integer),
            .sub => @subWithOverflow(a.integer, b.integer),
            .mul => @mulWithOverflow(a.integer, b.integer),
        };
        if (overflow != 0) return false;
        items[n - 2] = .{ .integer = r };
        self.stack.items.items.len = n - 1;
        return true;
    }

    /// Fast path for `lt`/`gt`/`leq`/`geq` on two Integers (see `intArith`).
    inline fn intCompare(self: *VM, op: OpCode) bool {
        const items = self.stack.items.items;
        const n = items.len;
        if (n < 2) return false;
        const a = items[n - 2];
        const b = items[n - 1];
        if (a != .integer or b != .integer) return false;
        const r = switch (op) {
            .lt => a.integer < b.integer,
            .gt => a.integer > b.integer,
            .leq => a.integer <= b.integer,
            .geq => a.integer >= b.integer,
            else => unreachable,
        };
        items[n - 2] = .{ .boolean = r };
        self.stack.items.items.len = n - 1;
        return true;
    }

    fn readByte(self: *VM) u8 {
        const b = self.chunk.code.items[self.ip];
        self.ip += 1;
        return b;
    }

    fn readU32(self: *VM) u32 {
        const hi: u32 = self.readU16();
        return (hi << 16) | self.readU16();
    }

    /// Reads a constant-pool index operand (a `u32`).
    fn readPool(self: *VM) u32 {
        return self.readU32();
    }

    fn readU16(self: *VM) u16 {
        const hi = self.readByte();
        const lo = self.readByte();
        return (@as(u16, hi) << 8) | lo;
    }

    /// Pops `b` then `a`, applies an allocator-taking `Value.OpError`-
    /// returning binary op (`sub`/`mul`/`div`/`mod`/`pow`), and pushes the
    /// result. Shared by every arithmetic opcode whose Zig signature takes
    /// an allocator (mirrors `.add`'s inline handling above, minus the
    /// `unreachable` on `DivisionByZero` that only `add` can claim).
    fn execBinaryOpValue(
        self: *VM,
        comptime op: fn (Value, Value, std.mem.Allocator) Value.OpError!Value,
    ) Error!void {
        const b = try self.stack.pop();
        const a = try self.stack.pop();
        const result = op(a, b, self.allocator) catch |err| return mapOpError(err);
        try self.stack.push(self.allocator, result);
    }

    fn mapOpError(err: Value.OpError) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TypeMismatch => error.TypeMismatch,
            error.DivisionByZero => error.DivisionByZero,
        };
    }

    fn mapStringError(err: string.Error) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TypeMismatch => error.TypeMismatch,
            error.ArgumentError => error.ArgumentError,
            error.IndexError => error.IndexError,
        };
    }

    /// Hands a freshly allocated runtime string to the VM: interns it (so
    /// it lives until `deinit`, like every other runtime string) and frees
    /// the temporary buffer it was built in.
    fn ownString(self: *VM, buf: []const u8) Error!Value {
        defer self.allocator.free(buf);
        return .{ .string = try self.internString(buf) };
    }

    /// Execute `add`. Numbers go through `Value.add`; `String + String`
    /// concatenates into a VM-owned string.
    fn execAdd(self: *VM) Error!void {
        const b = try self.stack.pop();
        const a = try self.stack.pop();
        if (try vm_bridge.binary(self, .add, a, b)) |result| return self.stack.push(self.allocator, result);
        const result = a.add(b, self.allocator) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TypeMismatch => error.TypeMismatch,
            error.DivisionByZero => unreachable, // add never divides
        };
        try self.stack.push(self.allocator, if (result == .string) try self.ownString(result.string) else result);
    }

    /// Execute `sub`: an object with a `-` of the tree-walker's (`Time - Time`)
    /// answers itself, everything else is numeric `Value.sub`.
    fn execSub(self: *VM) Error!void {
        const b = try self.stack.pop();
        const a = try self.stack.pop();
        const result = if (try vm_bridge.binary(self, .sub, a, b)) |r| r else a.sub(b, self.allocator) catch |err| return mapOpError(err);
        try self.stack.push(self.allocator, result);
    }

    /// Execute `mul`, matching the tree-walker's `evalBinaryValues`:
    /// `"ab" * 3` repeats the string (a negative count is an
    /// `ArgumentError`); everything else is numeric `Value.mul`.
    fn execMul(self: *VM) Error!void {
        const b = try self.stack.pop();
        const a = try self.stack.pop();
        if (a == .array) if (try vm_bridge.binary(self, .mul, a, b)) |r| return self.stack.push(self.allocator, if (r == .string) try self.ownString(r.string) else r);
        const result: Value = if (a == .string) blk: {
            if (b != .integer) return error.TypeMismatch;
            const buf = string.repeat(self.allocator, a.string, b.integer) catch |err| return mapStringError(err);
            break :blk try self.ownString(buf);
        } else a.mul(b, self.allocator) catch |err| return mapOpError(err);
        try self.stack.push(self.allocator, result);
    }

    /// Execute `lshift`, matching the tree-walker's `evalBinaryValues`:
    /// `array << x` appends in place and evaluates to the array,
    /// `"a" << "b"` concatenates into a new string (strings are immutable,
    /// as on the tree-walker), and Integers shift via `Value.lshift`.
    fn execLshift(self: *VM) Error!void {
        const b = try self.stack.pop();
        const a = try self.stack.pop();
        if (a == .object and a.object.native_sync != null) {
            try self.stack.push(self.allocator, a);
            try self.stack.push(self.allocator, b);
            const receiver_idx = self.stack.items.items.len - 2;
            if (try vm_threads.call(self, a, "<<", receiver_idx, null, false)) return;
            _ = try self.stack.pop();
            _ = try self.stack.pop();
        }
        const result: Value = switch (a) {
            .array => |list| blk: {
                list.append(self.allocator, b) catch return error.OutOfMemory;
                break :blk a;
            },
            .string => |s| blk: {
                if (b != .string) return error.TypeMismatch;
                const buf = string.concat(self.allocator, s, b.string) catch |err| return mapStringError(err);
                break :blk try self.ownString(buf);
            },
            else => a.lshift(b, self.allocator) catch |err| return mapOpError(err),
        };
        try self.stack.push(self.allocator, result);
    }

    /// Same as `execBinaryOpValue`, for the bitwise ops, whose Zig
    /// signature doesn't take an allocator (they never allocate). Shifts
    /// can promote to a big integer, so they go through `execBinaryOpValue`.
    fn execBinaryOpBitwise(
        self: *VM,
        comptime op: fn (Value, Value) Value.OpError!Value,
    ) Error!void {
        const b = try self.stack.pop();
        const a = try self.stack.pop();
        const result = op(a, b) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TypeMismatch => error.TypeMismatch,
            error.DivisionByZero => unreachable, // bitwise/shift ops never divide
        };
        try self.stack.push(self.allocator, result);
    }

    //--------------------------------------------------------------------
    // The top-level object, and loading other files
    //--------------------------------------------------------------------

    /// Whether `o` is `main`.
    fn isMainObject(o: *const value.Object) bool {
        return o.native_ffi == @as(?*anyopaque, &main_marker);
    }

    /// Whether `v` is `main`.
    fn isMainValue(_: *const VM, v: Value) bool {
        return v == .object and isMainObject(v.object);
    }

    /// The method `name` of `Object`: where the top-level `def`s are, and
    /// so what every receiver, a class or an Integer included, has left
    /// to try once its own lookup misses.
    pub fn objectMethod(self: *VM, name: []const u8) ?*value.UserFunction {
        const object = self.named_constants.get("Object") orelse return null;
        return findInstanceMethod(object.class, name);
    }

    /// The user-defined method `name` for a value that isn't an object or a
    /// class: one of its built-in class (`Integer`, `Array`, ...), that
    /// class's ancestors, or `Object`. A bare call (`implicit`) on main,
    /// which is `nil` here, sees only `Object`'s.
    fn builtinValueMethod(self: *VM, receiver: Value, name: []const u8, implicit: bool) ?*value.UserFunction {
        if (!(implicit and receiver == .nil)) {
            if (self.named_constants.get(receiver.typeName())) |constant| switch (constant) {
                .class => |class_obj| return findInstanceMethod(class_obj, name),
                else => {},
            };
        }
        return self.objectMethod(name);
    }

    /// Raise `NoMethodError` if `func` is private and the call names a
    /// receiver other than `self`.
    fn checkVisible(self: *VM, func: *value.UserFunction, receiver: Value, implicit: bool) Error!void {
        if (!func.private or implicit) return;
        if (receiver == .object) {
            const frame = try self.methodFrame();
            if (frame.self == .object and frame.self.object == receiver.object) return;
        }
        return self.failFmt(error.UnknownMethod, "private method '{s}' called for {f}", .{ func.name, @as(exceptions.Receiver, .{ .value = receiver }) });
    }

    /// `$LOAD_PATH`: the `lib_paths`, plus whatever the program adds.
    fn loadPathArray(self: *VM) Error!*value.Array {
        if (self.load_path) |list| return list;
        const list = array_mod.create(self.allocator) catch return error.OutOfMemory;
        for (self.lib_paths) |dir| list.append(self.allocator, .{ .string = dir }) catch return error.OutOfMemory;
        self.load_path = list;
        return list;
    }

    /// `$LOADED_FEATURES`.
    fn loadedFeaturesArray(self: *VM) Error!*value.Array {
        if (self.loaded_features) |list| return list;
        const list = array_mod.create(self.allocator) catch return error.OutOfMemory;
        self.loaded_features = list;
        return list;
    }

    const LoadKind = enum { require, require_relative, load };

    /// `exit` and `abort` end the process at once, so the `at_exit` blocks
    /// run first.
    fn beforeExit(self: *VM, method_name: []const u8) Error!void {
        if (std.mem.eql(u8, method_name, "exit") or std.mem.eql(u8, method_name, "abort")) try self.runAtExit();
    }

    /// Run the `at_exit` blocks, the last registered first. One that
    /// registers another runs it next.
    fn runAtExit(self: *VM) Error!void {
        while (self.at_exit_blocks.pop()) |block| {
            _ = try self.callBlock(block, self.blockEnvOf(block) orelse 0, &.{});
        }
    }

    /// Which of `require`, `require_relative` and `load` a receiver-less
    /// call to `name` is, if any. A method named `load` is common, so a
    /// user-defined one wins.
    fn loadKind(self: *VM, name: []const u8) ?LoadKind {
        if (std.mem.eql(u8, name, "require")) return .require;
        if (std.mem.eql(u8, name, "require_relative")) return .require_relative;
        if (std.mem.eql(u8, name, "load") and self.objectMethod("load") == null) return .load;
        return null;
    }

    fn fileIo(self: *const VM) std.Io {
        return self.io orelse vm_file.defaultIo();
    }

    /// Execute a call to `require`, `require_relative` or `load` with
    /// `argc` arguments above the receiver at `receiver_idx`: `true` if it
    /// loaded the file, `false` if `$LOADED_FEATURES` had it already, and a
    /// `LoadError` if there's no such file.
    ///
    /// The rules are the tree-walker's (`eval.zig`'s `evalRequire`):
    /// `require` looks in each `$LOAD_PATH` directory, or, for an
    /// absolute, `./`, `../` or `~` path, directly, trying the feature as
    /// given if it has a source extension and otherwise with `.fola` and
    /// `.rb`; a builtin library (`json`, `time`, ...) with no file for it
    /// is recorded and not read. A file loads once, by its real path, and
    /// is on `$LOADED_FEATURES` before it runs, so a circular `require` of
    /// it does nothing; if it raises, it comes off again, so it can be
    /// retried. `load` runs the file every time, without recording it.
    /// `require_relative` takes the path from the directory of the file
    /// the call is in.
    ///
    /// The file's code is compiled onto the end of the chunk and runs at
    /// the top level (`self` is `main`), with locals of its own; the
    /// methods, classes and constants it defines are the program's.
    fn execLoad(self: *VM, kind: LoadKind, receiver_idx: usize, argc: usize) Error!void {
        const most: usize = if (kind == .load) 2 else 1;
        if (argc < 1 or argc > most) {
            return self.failFmt(error.ArityMismatch, "wrong number of arguments (given {d}, expected {s})", .{ argc, if (kind == .load) "1..2" else "1" });
        }
        const feature = switch (self.stack.items.items[receiver_idx + 1]) {
            .string => |text| text,
            else => return self.fail(error.TypeMismatch, "no implicit conversion into String"),
        };
        const wrap = argc == 2 and self.stack.items.items[receiver_idx + 2].isTruthy();
        // The file's frame starts where the call's did.
        self.stack.items.shrinkRetainingCapacity(receiver_idx);
        if (wrap) return self.raiseNamed("NotImplementedError", "load with wrap is not supported");
        const loaded = (try self.loadFeature(kind, feature)) orelse return;
        try self.stack.push(self.allocator, .{ .boolean = loaded });
    }

    /// `execLoad` after its arguments: whether the file loaded, or `null`
    /// after raising an exception.
    fn loadFeature(self: *VM, kind: LoadKind, feature: []const u8) Error!?bool {
        const features = try self.loadedFeaturesArray();
        const path: []const u8 = switch (kind) {
            .require => (try self.findFeature(feature)) orelse {
                if (loading.builtinName(feature)) |bare| {
                    const recorded = std.fmt.allocPrint(self.allocator, "{s}.rb", .{bare}) catch return error.OutOfMemory;
                    if (featureLoaded(features, recorded)) return false;
                    features.append(self.allocator, .{ .string = recorded }) catch return error.OutOfMemory;
                    return true;
                }
                // Not a Fola file: a native extension, which the tree-walker
                // loads (see `vm_bridge.zig`), or a `LoadError`.
                if (try vm_bridge.invoke(self, null, "require", &.{.{ .string = feature }}, null)) |loaded| return loaded.isTruthy();
                try self.raiseLoadError(feature);
                return null;
            },
            .require_relative => (try self.findRelative(feature)) orelse {
                try self.raiseLoadError(feature);
                return null;
            },
            .load => (try self.findForLoad(feature)) orelse {
                try self.raiseLoadError(feature);
                return null;
            },
        };
        if (kind == .load) {
            return if (try self.runSourceFile(path)) true else null;
        }

        const real = vm_file.realPath(self.fileIo(), self.allocator, path) catch {
            try self.raiseLoadError(feature);
            return null;
        };
        if (featureLoaded(features, real)) return false;
        // Recorded before the file runs, so a circular `require` of it is a
        // no-op; dropped again if loading fails, so it can be retried.
        features.append(self.allocator, .{ .string = real }) catch return error.OutOfMemory;
        const ran = self.runSourceFile(path) catch |err| {
            forgetFeature(features, real);
            return err;
        };
        if (!ran) {
            forgetFeature(features, real);
            return null;
        }
        return true;
    }

    fn raiseLoadError(self: *VM, name: []const u8) Error!void {
        const message = std.fmt.allocPrint(self.allocator, "cannot load such file -- {s}", .{name}) catch return error.OutOfMemory;
        return self.raiseNamed("LoadError", message);
    }

    fn featureLoaded(features: *value.Array, feature: []const u8) bool {
        for (features.items) |item| {
            if (item == .string and std.mem.eql(u8, item.string, feature)) return true;
        }
        return false;
    }

    fn forgetFeature(features: *value.Array, feature: []const u8) void {
        for (features.items, 0..) |item, i| {
            if (item == .string and std.mem.eql(u8, item.string, feature)) {
                _ = features.orderedRemove(i);
                return;
            }
        }
    }

    fn isSourceFile(self: *const VM, path: []const u8) bool {
        return vm_file.kindOf(self.fileIo(), path, true) == .file;
    }

    /// `name` as the path `require`/`load` use as-is instead of searching
    /// `$LOAD_PATH`: absolute, `./`/`../`-relative, or `~`-prefixed.
    fn explicitPath(self: *VM, name: []const u8) Error!?[]const u8 {
        if (vm_file.isAbsolute(name) or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
            std.mem.startsWith(u8, name, "./") or std.mem.startsWith(u8, name, "../"))
        {
            return name;
        }
        if (name.len > 0 and name[0] == '~') {
            const cwd = vm_file.currentPath(self.fileIo(), self.allocator) catch return null;
            return vm_file.expandPath(self.allocator, name, null, cwd, self.home_dir) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => null,
            };
        }
        return null;
    }

    /// The first `$LOAD_PATH` directory holding a file `name`, joined to it.
    fn searchLoadPath(self: *VM, name: []const u8) Error!?[]const u8 {
        const dirs = try self.loadPathArray();
        for (dirs.items) |entry| {
            if (entry != .string) continue;
            const path = vm_file.join(self.allocator, &.{ entry.string, name }) catch return error.OutOfMemory;
            if (self.isSourceFile(path)) return path;
        }
        return null;
    }

    /// The file `require` loads for `feature`, or `null`.
    fn findFeature(self: *VM, feature: []const u8) Error!?[]const u8 {
        const ext = vm_file.extname(feature);
        const has_extension = for (loading.source_extensions) |e| {
            if (std.mem.eql(u8, ext, e)) break true;
        } else false;
        const direct = try self.explicitPath(feature);
        for (loading.source_extensions) |e| {
            if (direct) |base| {
                const path = if (has_extension) base else std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base, e }) catch return error.OutOfMemory;
                if (self.isSourceFile(path)) return path;
            } else {
                const candidate = if (has_extension) feature else std.fmt.allocPrint(self.allocator, "{s}{s}", .{ feature, e }) catch return error.OutOfMemory;
                if (try self.searchLoadPath(candidate)) |path| return path;
            }
            if (has_extension) break;
        }
        return null;
    }

    /// The file `require_relative` loads for `feature`: found from the
    /// directory of the file the call is in, as an absolute path.
    fn findRelative(self: *VM, feature: []const u8) Error!?[]const u8 {
        const dir = vm_file.dirname(self.chunk.fileAt(self.inst_ip));
        const cwd = vm_file.currentPath(self.fileIo(), self.allocator) catch return null;
        const full = vm_file.expandPath(self.allocator, feature, dir, cwd, self.home_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return self.findFeature(full);
    }

    /// The file `load` runs for `name`: as given, with no extension added;
    /// a relative one is looked up in `$LOAD_PATH`, then the current
    /// directory.
    fn findForLoad(self: *VM, name: []const u8) Error!?[]const u8 {
        if (try self.explicitPath(name)) |path| return if (self.isSourceFile(path)) path else null;
        if (try self.searchLoadPath(name)) |path| return path;
        return if (self.isSourceFile(name)) name else null;
    }

    /// Read, parse, compile and run the file at `path` at the top level,
    /// in a frame of its own whose `self` is `main`. `false` if that
    /// raised a `LoadError` or `SyntaxError` instead (a file whose own code
    /// raises comes out as the error `execute` unwinds with).
    ///
    /// The parsed file is kept until `deinit`, since what it defines
    /// points into it.
    fn runSourceFile(self: *VM, path: []const u8) Error!bool {
        const source = vm_file.readFile(self.fileIo(), self.backing, path) catch {
            try self.raiseLoadError(path);
            return false;
        };
        defer self.backing.free(source);
        const parse = self.parser orelse {
            try self.raiseLoadError(path);
            return false;
        };
        const parsed = switch (try parse(self.backing, path, source)) {
            .parsed => |p| p,
            .syntax_error => |message| {
                defer self.backing.free(message);
                try self.raiseNamed("SyntaxError", try self.internString(message));
                return false;
            },
        };
        self.parsed_sources.append(self.backing, parsed) catch {
            parsed.release(parsed.context);
            return error.OutOfMemory;
        };
        const name = self.backing.dupe(u8, path) catch return error.OutOfMemory;
        self.owned_paths.append(self.backing, name) catch {
            self.backing.free(name);
            return error.OutOfMemory;
        };
        // The first file goes after the main program, with a byte between
        // that nothing runs, so that the program's end isn't a file's start.
        if (self.main_end == std.math.maxInt(usize)) {
            self.main_end = self.chunk.code.items.len;
            self.chunk.code.append(self.backing, 0) catch return error.OutOfMemory;
        }
        const start = compiler.Compiler.compileOnto(self.backing, self.chunk, parsed.root, name, &self.loaded_names) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const message = std.fmt.allocPrint(self.allocator, "{s}: cannot compile ({s})", .{ path, @errorName(err) }) catch return error.OutOfMemory;
                try self.raiseNamed("SyntaxError", message);
                return false;
            },
        };

        // Like a block a built-in runs (`callBlock`): a nested dispatch
        // loop, out of reach of the handlers around the call, that ends
        // when the file's frame returns.
        if (exceptions.stackExhausted()) return error.SystemStackError;
        const depth = self.frames.items.len;
        const saved_floor = self.floor;
        const saved_ip = self.ip;
        const saved_inst_ip = self.inst_ip;
        defer self.inst_ip = saved_inst_ip;
        self.floor = depth;
        defer self.floor = saved_floor;
        const call_ip = self.callSite();
        try self.pushFrame(self.allocator, null, null, self.main_object);
        self.frames.items[depth].call_ip = call_ip;
        self.ip = start;
        _ = try self.execute(depth);
        self.ip = saved_ip;
        return true;
    }

    /// Whether the program defines a method `name` that a call on
    /// `receiver` would reach.
    pub fn hasUserMethod(self: *VM, receiver: Value, name: []const u8) bool {
        const found = switch (receiver) {
            .object => |o| findInstanceMethod(o.class, name),
            .class => |c| findSingletonMethod(c, name),
            else => null,
        };
        return found != null or self.objectMethod(name) != null;
    }

    /// The calls that run code at run time, with the scope `scope_hint`
    /// described (see `evalString`): `eval(source)`, `local_variables`,
    /// and, on any receiver, `instance_eval(source)` (`self` is the
    /// receiver) and `class_eval`/`module_eval(source)` (on a class). `false`,
    /// leaving the stack alone, if it's none of them.
    fn execScoped(self: *VM, receiver: Value, method_name: []const u8, receiver_idx: usize, argc: usize, implicit: bool) Error!bool {
        const args = self.stack.items.items[receiver_idx + 1 ..];
        const is_eval = std.mem.eql(u8, method_name, "eval");
        const is_instance = std.mem.eql(u8, method_name, "instance_eval");
        const is_class = std.mem.eql(u8, method_name, "class_eval") or std.mem.eql(u8, method_name, "module_eval");
        if (std.mem.eql(u8, method_name, "local_variables")) {
            if (argc != 0 or !implicit) return false;
            const names = array_mod.create(self.allocator) catch return error.OutOfMemory;
            var scopes = std.mem.splitScalar(u8, self.scope_hint, instructions.scope_separator);
            while (scopes.next()) |scope| {
                var it = std.mem.splitScalar(u8, scope, instructions.name_separator);
                while (it.next()) |name| {
                    if (!isVariableName(name)) continue;
                    const symbol: Value = .{ .symbol = try self.internString(name) };
                    const seen = for (names.items) |item| {
                        if (item.equals(symbol)) break true;
                    } else false;
                    if (!seen) names.append(self.allocator, symbol) catch return error.OutOfMemory;
                }
            }
            self.stack.items.shrinkRetainingCapacity(receiver_idx);
            try self.stack.push(self.allocator, .{ .array = names });
            return true;
        }
        if (!(is_eval or is_instance or is_class)) return false;
        if (is_class and receiver != .class) return false;
        if ((is_eval or std.mem.eql(u8, method_name, "local_variables")) and !implicit) return false;
        if (argc < 1 or args[0] != .string) return false;
        const eval_self: ?Value = if (is_eval) null else receiver;
        if (argc > 1 and is_eval and args[1] != .nil) {
            self.stack.items.shrinkRetainingCapacity(receiver_idx);
            try self.raiseNamed("NotImplementedError", "eval with a binding is not supported");
            return true;
        }
        const source = args[0].string;
        const result = (try self.evalString(source, eval_self)) orelse return true;
        self.stack.items.shrinkRetainingCapacity(receiver_idx);
        try self.stack.push(self.allocator, result);
        return true;
    }

    /// Whether `name` names a variable a program can read, rather than a
    /// hidden one the compiler made.
    fn isVariableName(name: []const u8) bool {
        if (name.len == 0) return false;
        const first = name[0];
        return std.ascii.isAlphabetic(first) or first == '_' or first >= 0x80;
    }

    /// Parse, compile and run `source` as a block written where the last
    /// `scope_hint` says (so that it reads and writes the variables there),
    /// with `self` of the calling frame, or `eval_self`. Its value, or
    /// `null` after raising `SyntaxError` for code that doesn't parse or
    /// compile. A failure inside the code is the exception `execute`
    /// unwinds with.
    ///
    /// Like a loaded file, the parsed code is kept until `deinit`, since
    /// what it defines points into it.
    fn evalString(self: *VM, source: []const u8, eval_self: ?Value) Error!?Value {
        const parse = self.locals_parser orelse {
            try self.raiseNamed("NotImplementedError", "eval is not available: no parser was supplied");
            return null;
        };
        // The scopes, innermost first, and every variable name in them.
        var scopes: std.ArrayListUnmanaged([]const []const u8) = .empty;
        defer {
            for (scopes.items) |names| self.backing.free(names);
            scopes.deinit(self.backing);
        }
        var visible: std.ArrayListUnmanaged([]const u8) = .empty;
        defer visible.deinit(self.backing);
        var parts = std.mem.splitScalar(u8, self.scope_hint, instructions.scope_separator);
        while (parts.next()) |part| {
            var names: std.ArrayListUnmanaged([]const u8) = .empty;
            errdefer names.deinit(self.backing);
            if (part.len > 0) {
                var it = std.mem.splitScalar(u8, part, instructions.name_separator);
                while (it.next()) |name| {
                    names.append(self.backing, name) catch return error.OutOfMemory;
                    if (!isVariableName(name)) continue;
                    const seen = for (visible.items) |v| {
                        if (std.mem.eql(u8, v, name)) break true;
                    } else false;
                    if (!seen) visible.append(self.backing, name) catch return error.OutOfMemory;
                }
            }
            const owned = names.toOwnedSlice(self.backing) catch return error.OutOfMemory;
            scopes.append(self.backing, owned) catch {
                self.backing.free(owned);
                return error.OutOfMemory;
            };
        }

        const path = "(eval)";
        const parsed = switch (try parse(self.backing, path, source, visible.items)) {
            .parsed => |p| p,
            .syntax_error => |message| {
                defer self.backing.free(message);
                try self.raiseNamed("SyntaxError", try self.internString(message));
                return null;
            },
        };
        self.parsed_sources.append(self.backing, parsed) catch {
            parsed.release(parsed.context);
            return error.OutOfMemory;
        };
        if (self.main_end == std.math.maxInt(usize)) {
            self.main_end = self.chunk.code.items.len;
            self.chunk.code.append(self.backing, 0) catch return error.OutOfMemory;
        }
        const start = compiler.Compiler.compileEval(self.backing, self.chunk, parsed.root, path, &self.loaded_names, scopes.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const message = std.fmt.allocPrint(self.allocator, "(eval): cannot compile ({s})", .{@errorName(err)}) catch return error.OutOfMemory;
                try self.raiseNamed("SyntaxError", message);
                return null;
            },
        };
        const block = self.allocator.create(value.Closure) catch return error.OutOfMemory;
        block.* = .{ .params = &.{}, .body = undefined, .env = undefined, .bytecode_start = start };
        self.eval_self = eval_self;
        defer self.eval_self = null;
        return try self.callBlock(block, self.frames.items.len - 1, &.{});
    }

    /// What running one input of a session came to (see `runInput`).
    pub const InputResult = union(enum) {
        /// The input's value.
        value: Value,
        /// The exception it ended with, uncaught.
        exception: Value,
        /// Why it didn't parse or compile.
        syntax_error: []const u8,
    };

    /// Start a session: a VM that runs one input after another (a REPL),
    /// in one top-level frame, so that the variables, methods, classes and
    /// constants an input defines are there for the next. `chunk` may be
    /// empty. Needs `locals_parser` set, and ends with `deinit`.
    pub fn startSession(self: *VM) Error!void {
        try self.rootSelf();
        if (self.main_object == .nil) {
            const main = try self.allocateObject(try self.builtinClass("Object"));
            main.native_ffi = &main_marker;
            self.main_object = .{ .object = main };
        }
        self.frames.clearRetainingCapacity();
        try self.pushFrame(self.allocator, null, null, self.main_object);
    }

    /// Parse, compile and run `source` (named `path` in backtraces) in the
    /// session's top-level frame (see `startSession`). The variables the
    /// session already has are in scope, and the ones `source` assigns
    /// stay for the inputs after. An exception `source` doesn't rescue
    /// ends only that input.
    pub fn runInput(self: *VM, path: []const u8, source: []const u8) Error!InputResult {
        const parse = self.locals_parser orelse return error.NoParser;
        const parsed = switch (try parse(self.backing, path, source, self.session_locals.items)) {
            .parsed => |p| p,
            .syntax_error => |message| {
                defer self.backing.free(message);
                return .{ .syntax_error = try self.internString(message) };
            },
        };
        self.parsed_sources.append(self.backing, parsed) catch {
            parsed.release(parsed.context);
            return error.OutOfMemory;
        };
        const name = self.backing.dupe(u8, path) catch return error.OutOfMemory;
        self.owned_paths.append(self.backing, name) catch {
            self.backing.free(name);
            return error.OutOfMemory;
        };
        const start = compiler.Compiler.compileInput(self.backing, self.chunk, parsed.root, name, &self.loaded_names, &self.session_locals) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const message = std.fmt.allocPrint(self.allocator, "{s}: cannot compile ({s})", .{ path, @errorName(err) }) catch return error.OutOfMemory;
                return .{ .syntax_error = try self.internString(message) };
            },
        };
        // The input ends here; a file it requires is compiled after a byte
        // that nothing runs, so that it isn't mistaken for the end.
        self.main_end = self.chunk.code.items.len;
        self.chunk.code.append(self.backing, 0) catch return error.OutOfMemory;

        // Whatever an earlier input left half done is gone.
        self.frames.shrinkRetainingCapacity(1);
        self.handlers.clearRetainingCapacity();
        self.active_handler = null;
        self.floor = 0;
        self.unwinding = .{ .nil = {} };
        self.uncaught_exception = .{ .nil = {} };
        self.current_exception = .{ .nil = {} };
        // The locals window holds the variables the input found and, once
        // its first instructions ran, the ones it added.
        const keep = self.session_locals.items.len;
        self.ip = start;
        const result = self.execute(0) catch |err| switch (err) {
            error.UncaughtException => {
                self.fitSessionStack(keep);
                return .{ .exception = self.uncaught_exception };
            },
            else => {
                self.fitSessionStack(keep);
                return err;
            },
        };
        self.fitSessionStack(keep);
        return .{ .value = result };
    }

    /// Trim (or pad, if the input stopped before it added its variables)
    /// the session's operand stack to its `keep` variables.
    fn fitSessionStack(self: *VM, keep: usize) void {
        const items = &self.stack.items;
        if (items.items.len > keep) items.shrinkRetainingCapacity(keep);
        while (items.items.len < keep) items.append(self.allocator, .{ .nil = {} }) catch return;
    }

    /// Runs the chunk to completion, returning the value left on top of the
    /// stack (or `nil` if the stack ended up empty), matching how a
    /// top-level program's compiled statement list always leaves exactly
    /// one value on the stack (see `compiler.zig`'s `compileStatements`).
    pub fn run(self: *VM) Error!Value {
        try self.rootSelf();
        if (self.main_object == .nil) {
            const main = try self.allocateObject(try self.builtinClass("Object"));
            main.native_ffi = &main_marker;
            self.main_object = .{ .object = main };
        }
        try self.pushFrame(self.allocator, null, null, self.main_object);
        defer _ = self.popFrame() catch {};
        // The program is over when the main thread is: the others stop.
        defer vm_threads.shutdown(self);
        const result = self.execute(0) catch |err| {
            // An uncaught exception: the `at_exit` blocks still run (the
            // frames it left are what they see), and it is reported after.
            if (err == error.UncaughtException) {
                const uncaught = self.uncaught_exception;
                self.runAtExit() catch {};
                vm_bridge.runExitTrap(self) catch {};
                self.uncaught_exception = uncaught;
            }
            // The main thread was killed (a signal trapped with "EXIT",
            // `Thread.main.kill`): the script ends normally.
            if (err == error.ThreadKilled) {
                self.runAtExit() catch {};
                vm_bridge.runExitTrap(self) catch {};
                return .{ .nil = {} };
            }
            return err;
        };
        // The program ended normally: its `at_exit` blocks run, then its
        // `EXIT` trap, while its locals are still there.
        try self.runAtExit();
        try vm_bridge.runExitTrap(self);
        return result;
    }

    /// Register the VM struct as a heap root, wherever it now lives (it may
    /// have moved since `init`, or since the last `run`): its fields hold
    /// the stack, frames, globals and tables, and the struct needn't be on
    /// the scanned machine stack.
    fn rootSelf(self: *VM) Error!void {
        const range = std.mem.asBytes(self);
        if (self.heap.roots.items.len == 0) {
            self.heap.addRoot(range) catch return error.OutOfMemory;
        } else self.heap.roots.items[0] = range;
    }

    /// Run the dispatch loop until the code ends, or, for a block a
    /// built-in runs (`callBlock`), until the frame stack is back down to
    /// `stop_depth` frames, returning that block's value.
    ///
    /// An exception raised in a nested loop whose handler is in an outer
    /// one comes out of the nested loop as `error.Unwind` (see
    /// `execRaise`), through the built-in, and is raised again here, in
    /// the loop that can reach the handler.
    ///
    /// A runtime failure (a Zig error such as `error.DivisionByZero`) is
    /// raised here as its Ruby exception (see `exceptions.forError`), with
    /// the message `fail` recorded for it if any.
    fn execute(self: *VM, stop_depth: usize) Error!Value {
        while (true) {
            return self.dispatch(stop_depth) catch |err| {
                if (err == error.Unwind) {
                    try self.stack.push(self.allocator, self.unwinding);
                    self.unwinding = .{ .nil = {} };
                    try self.execRaise();
                    continue;
                }
                const failure = self.failure;
                self.failure = null;
                const exc = exceptions.forError(err) orelse return err;
                const message = if (failure) |f| (if (f.err == err) f.message else exc.message) else exc.message;
                try self.raiseNamed(exc.class, message);
                continue;
            };
        }
    }

    /// Record `message` as what the exception for `err` should say, and
    /// return `err` for the failing instruction to report (`execute`
    /// raises it). For failures where the VM knows more than
    /// `exceptions.forError`'s generic message.
    fn fail(self: *VM, err: Error, message: []const u8) Error {
        self.failure = .{ .err = err, .message = message };
        return err;
    }

    /// `fail` with a message built from `fmt` and `args`.
    fn failFmt(self: *VM, err: Error, comptime fmt: []const u8, args: anytype) Error {
        const buf = std.fmt.allocPrint(self.allocator, fmt, args) catch return error.OutOfMemory;
        defer self.allocator.free(buf);
        return self.fail(err, try self.internString(buf));
    }

    /// The `NoMethodError` for calling `method_name` on `receiver`
    /// (`implicit`: a receiver-less call, whose `nil` self is the
    /// top-level object), worded as the tree-walker words it.
    fn noMethod(self: *VM, method_name: []const u8, receiver: Value, implicit: bool) Error {
        const named: exceptions.Receiver = if (implicit and (receiver == .nil or self.isMainValue(receiver))) .main else .{ .value = receiver };
        return self.failFmt(error.UnknownMethod, "undefined method '{s}' for {f}", .{ method_name, named });
    }

    //--------------------------------------------------------------------
    // Backtraces
    //--------------------------------------------------------------------

    /// One backtrace entry: a call, at the line it's made on, named after
    /// the method it calls.
    const Site = struct { file: []const u8, line: u32, label: []const u8 };

    /// The `call_ip` of a frame entered by a call (see `CallFrame.call_ip`),
    /// if the instruction being executed is one.
    fn callSite(self: *const VM) ?usize {
        const code = self.chunk.code.items;
        if (self.inst_ip >= code.len or code[self.inst_ip] >= std.meta.fields(OpCode).len) return null;
        return switch (@as(OpCode, @enumFromInt(code[self.inst_ip]))) {
            .call, .call_method, .call_method_block => self.inst_ip,
            else => null,
        };
    }

    /// The method name operand of the `call_method`/`call_method_block`
    /// instruction at `offset`.
    fn calledName(self: *const VM, offset: usize) []const u8 {
        const code = self.chunk.code.items;
        const idx = std.mem.readInt(u32, code[offset + 1 ..][0..4], .big);
        return self.chunk.constants.get(idx).symbol;
    }

    /// The method a frame's call called (see `CallFrame.call_ip`).
    fn frameLabel(self: *const VM, frame: *const CallFrame, call_ip: usize) []const u8 {
        return switch (@as(OpCode, @enumFromInt(self.chunk.code.items[call_ip]))) {
            .call => if (frame.function) |f| f.name else self.methodLabel(),
            else => self.calledName(call_ip),
        };
    }

    /// The name of the method the current frame is running in (for a
    /// block, the method it was written in), or `<main>` at the top level.
    fn methodLabel(self: *const VM) []const u8 {
        if (self.frames.items.len == 0) return "<main>";
        var scope: Scope = .{ .own = self.frames.items.len - 1 };
        while (self.scopeFrame(scope)) |frame| {
            if (frame.function) |f| return f.name;
            if (frame.closure == null) break;
            scope = self.scopeParent(scope) orelse break;
        }
        return "<main>";
    }

    /// What the instruction being executed calls, for the innermost entry
    /// of a backtrace taken there: the method a call names, `raise` for a
    /// `raise`, an operator's method (`/` for `1 / 0`), and otherwise the
    /// method it's in.
    fn currentLabel(self: *const VM) []const u8 {
        const code = self.chunk.code.items;
        if (self.inst_ip >= code.len or code[self.inst_ip] >= std.meta.fields(OpCode).len) return self.methodLabel();
        return switch (@as(OpCode, @enumFromInt(code[self.inst_ip]))) {
            .call_method, .call_method_block => self.calledName(self.inst_ip),
            .call => if (self.calling) |f| f.name else self.methodLabel(),
            .raise, .build_exception => "raise",
            .invoke_super => "super",
            .yield_op => "yield",
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .mod => "%",
            .pow => "**",
            .negate => "-@",
            .eq => "==",
            .neq => "!=",
            .lt => "<",
            .gt => ">",
            .leq => "<=",
            .geq => ">=",
            .bit_and => "&",
            .bit_or => "|",
            .bit_xor => "^",
            .lshift => "<<",
            .rshift => ">>",
            else => self.methodLabel(),
        };
    }

    /// The live call sites, innermost first, as the tree-walker records
    /// them: with `with_current`, the instruction being executed (see
    /// `currentLabel`), then one per frame a call started, at that call.
    fn collectSites(self: *const VM, allocator: std.mem.Allocator, with_current: bool) Error![]Site {
        var sites: std.ArrayListUnmanaged(Site) = .empty;
        errdefer sites.deinit(allocator);
        if (with_current) {
            sites.append(allocator, .{ .file = self.chunk.fileAt(self.inst_ip), .line = self.chunk.lineAt(self.inst_ip), .label = self.currentLabel() }) catch return error.OutOfMemory;
        }
        var i = self.frames.items.len;
        while (i > 0) {
            i -= 1;
            const frame = &self.frames.items[i];
            const call_ip = frame.call_ip orelse continue;
            sites.append(allocator, .{ .file = self.chunk.fileAt(call_ip), .line = self.chunk.lineAt(call_ip), .label = self.frameLabel(frame, call_ip) }) catch return error.OutOfMemory;
        }
        return sites.toOwnedSlice(allocator) catch error.OutOfMemory;
    }

    /// `path:line:in `label'`, as the tree-walker writes a backtrace entry.
    fn formatSite(self: *VM, site: Site) Error![]const u8 {
        const buf = std.fmt.allocPrint(self.allocator, "{s}:{d}:in `{s}'", .{ site.file, site.line, site.label }) catch return error.OutOfMemory;
        defer self.allocator.free(buf);
        return self.internString(buf);
    }

    /// A backtrace from here (see `collectSites`) as an Array, dropping
    /// the first `skip` entries and keeping at most `limit`: of strings, or
    /// of `Thread::Backtrace::Location`s (`locations`).
    fn backtrace(self: *VM, with_current: bool, skip: usize, limit: ?usize, locations: bool) Error!Value {
        const sites = try self.collectSites(self.allocator, with_current);
        defer self.allocator.free(sites);
        const start = @min(skip, sites.len);
        const end = if (limit) |l| @min(sites.len, start +| l) else sites.len;

        const list = self.allocator.create(value.Array) catch return error.OutOfMemory;
        list.* = .empty;
        list.ensureTotalCapacity(self.allocator, end - start) catch return error.OutOfMemory;

        const location_class = if (locations) try self.builtinClass("Thread::Backtrace::Location") else undefined;
        for (sites[start..end]) |site| {
            const text: Value = .{ .string = try self.formatSite(site) };
            if (!locations) {
                list.appendAssumeCapacity(text);
                continue;
            }
            const obj = try self.allocateObject(location_class);
            list.appendAssumeCapacity(.{ .object = obj });
            const ivars = [_]struct { []const u8, Value }{
                .{ "@path", .{ .string = site.file } },
                .{ "@lineno", .{ .integer = site.line } },
                .{ "@label", .{ .string = site.label } },
                .{ "@to_s", text },
            };
            for (ivars) |iv| obj.ivars.put(self.allocator, iv[0], iv[1]) catch return error.OutOfMemory;
        }
        return .{ .array = list };
    }

    /// `caller`/`caller_locations(start = 0, length = nil)`, with
    /// `args_idx..` holding the call's `argc` arguments: the call sites
    /// enclosing this one, from `start` on, as the tree-walker lists them
    /// (`evalCaller`).
    fn execCaller(self: *VM, args_idx: usize, argc: usize, locations: bool) Error!Value {
        if (argc > 2) return self.failFmt(error.ArityMismatch, "wrong number of arguments (given {d}, expected 0..2)", .{argc});
        var counts: [2]?usize = .{ 0, null };
        for (self.stack.items.items[args_idx .. args_idx + argc], 0..) |arg, i| {
            if (arg == .nil and i == 1) continue;
            const n = try intArg(arg);
            if (n < 0) return self.failFmt(error.ArgumentError, "negative {s} ({d})", .{ if (i == 0) "level" else "size", n });
            counts[i] = @intCast(n);
        }
        return self.backtrace(false, counts[0].?, counts[1], locations);
    }

    /// `location.method_name` for the built-in `Thread::Backtrace::Location`
    /// methods (`caller_locations`' entries), or `null` if it isn't one.
    fn locationMethod(location: *value.Object, method_name: []const u8, argc: usize) ?Value {
        if (argc != 0) return null;
        const names = [_]struct { []const u8, []const u8 }{
            .{ "path", "@path" },
            .{ "absolute_path", "@path" },
            .{ "lineno", "@lineno" },
            .{ "label", "@label" },
            .{ "base_label", "@label" },
            .{ "to_s", "@to_s" },
        };
        for (names) |entry| {
            if (std.mem.eql(u8, method_name, entry[0])) return location.ivars.get(entry[1]) orelse Value{ .nil = {} };
        }
        return null;
    }

    /// Write the exception `run` left uncaught (`uncaught_exception`, after
    /// `error.UncaughtException`) the way `fola run` reports it for the
    /// tree-walker, naming the script `path`.
    pub fn writeUncaught(self: *const VM, writer: *std.Io.Writer, path: []const u8) std.Io.Writer.Error!void {
        try exceptions.writeExceptionReport(writer, path, self.uncaught_exception);
    }

    /// `execute`'s loop, without its handling of `error.Unwind`.
    fn dispatch(self: *VM, stop_depth: usize) Error!Value {
        while (self.ip < self.chunk.code.items.len and self.ip != self.main_end) {
            // Let other threads run, and stop if this one was killed.
            if (self.scheduler != null) try vm_threads.checkpoint(self);
            self.inst_ip = self.ip;
            const byte = self.readByte();
            if (byte >= std.meta.fields(OpCode).len) return error.InvalidOpcode;
            const op: OpCode = @enumFromInt(byte);
            switch (op) {
                .push_const => {
                    const idx = self.readPool();
                    try self.stack.push(self.allocator, self.chunk.constants.get(idx));
                },
                .push_local => {
                    const slot = self.readU16();
                    try self.execGetLocal(self.allocator, slot);
                },
                .set_local => {
                    const slot = self.readU16();
                    try self.execSetLocal(self.allocator, slot);
                },
                .pop => _ = try self.stack.pop(),
                .dup => try self.stack.dup(self.allocator),
                .swap => try self.stack.swap(),

                .add => if (!self.intArith(.add)) try self.execAdd(),
                .sub => if (!self.intArith(.sub)) try self.execSub(),
                .mul => if (!self.intArith(.mul)) try self.execMul(),
                .div => try self.execBinaryOpValue(Value.div),
                .mod => try self.execBinaryOpValue(Value.mod),
                .pow => try self.execBinaryOpValue(Value.pow),
                .bit_and => try self.execBinaryOpBitwise(Value.bitwiseAnd),
                .bit_or => try self.execBinaryOpBitwise(Value.bitwiseOr),
                .bit_xor => try self.execBinaryOpBitwise(Value.bitwiseXor),
                .lshift => try self.execLshift(),
                .rshift => try self.execBinaryOpValue(Value.rshift),

                .eq, .neq => {
                    const b = try self.stack.pop();
                    const a = try self.stack.pop();
                    const bop: ast.BinOp = if (op == .eq) .eq else .neq;
                    if (a == .object) if (try self.comparableApply(a, "==", &.{b})) |r| {
                        try self.stack.push(self.allocator, .{ .boolean = r.isTruthy() == (op == .eq) });
                        continue;
                    };
                    const result = (try vm_bridge.binary(self, bop, a, b)) orelse Value{ .boolean = a.equals(b) == (op == .eq) };
                    try self.stack.push(self.allocator, result);
                },
                .lt, .gt, .leq, .geq => {
                    if (self.intCompare(op)) continue;
                    const b = try self.stack.pop();
                    const a = try self.stack.pop();
                    if (a == .object) if (try self.comparableApply(a, switch (op) {
                        .lt => "<",
                        .gt => ">",
                        .leq => "<=",
                        else => ">=",
                    }, &.{b})) |r| {
                        try self.stack.push(self.allocator, r);
                        continue;
                    };
                    if (try vm_bridge.binary(self, switch (op) {
                        .lt => .lt,
                        .gt => .gt,
                        .leq => .leq,
                        else => .geq,
                    }, a, b)) |result| {
                        try self.stack.push(self.allocator, result);
                        continue;
                    }
                    const order = a.compare(b) catch return error.TypeMismatch;
                    const result = switch (op) {
                        .lt => order == .lt,
                        .gt => order == .gt,
                        .leq => order != .gt,
                        .geq => order != .lt,
                        else => unreachable,
                    };
                    try self.stack.push(self.allocator, .{ .boolean = result });
                },
                .and_op => {
                    const b = try self.stack.pop();
                    const a = try self.stack.pop();
                    try self.stack.push(self.allocator, .{ .boolean = a.isTruthy() and b.isTruthy() });
                },
                .or_op => {
                    const b = try self.stack.pop();
                    const a = try self.stack.pop();
                    try self.stack.push(self.allocator, .{ .boolean = a.isTruthy() or b.isTruthy() });
                },
                .not_op => {
                    const a = try self.stack.pop();
                    try self.stack.push(self.allocator, .{ .boolean = !a.isTruthy() });
                },
                .negate => {
                    const a = try self.stack.pop();
                    const result: Value = switch (a) {
                        .integer => |n| .{ .integer = -n },
                        .float => |f| .{ .float = -f },
                        else => return error.TypeMismatch,
                    };
                    try self.stack.push(self.allocator, result);
                },

                .push_nil => try self.stack.push(self.allocator, .{ .nil = {} }),
                .push_true => try self.stack.push(self.allocator, .{ .boolean = true }),
                .push_false => try self.stack.push(self.allocator, .{ .boolean = false }),

                .jump_if_false => {
                    const target = self.readU32();
                    const cond = try self.stack.pop();
                    if (!cond.isTruthy()) self.ip = target;
                },
                .jump_if_true => {
                    const target = self.readU32();
                    const cond = try self.stack.pop();
                    if (cond.isTruthy()) self.ip = target;
                },

                .return_op => {
                    const result = try self.stack.pop();
                    const frame = try self.popFrame();
                    // A block frame (`closure != null`) must never take the
                    // top-level short-circuit below — only `return_block`
                    // ends a block, always resuming its yielding caller.
                    if (frame.function == null and frame.closure == null) return result;
                    self.ip = self.currentFrame().?.ip;
                    const returned = if (frame.return_self) frame.self else result;
                    // A method a built-in ran (`callMethodNamed`) is done.
                    if (self.frames.items.len == stop_depth) return returned;
                    try self.stack.push(self.allocator, returned);
                },

                .return_block => {
                    const result = try self.stack.pop();
                    _ = try self.popFrame();
                    self.ip = self.currentFrame().?.ip;
                    // The block a built-in ran (`callBlock`) is done.
                    if (self.frames.items.len == stop_depth) return result;
                    try self.stack.push(self.allocator, result);
                },

                .call => try self.execCall(),
                .call_method => try self.execCallMethod(false),
                .call_method_block => try self.execCallMethod(true),
                .invoke_super => try self.execInvokeSuper(),
                .push_upvalue => try self.execPushUpvalue(),
                .set_upvalue => try self.execSetUpvalue(),
                .block_given => try self.stack.push(self.allocator, .{ .boolean = self.currentFrame().?.block != null }),
                .match_exception => try self.execMatchException(),
                .build_exception => try self.execBuildException(),
                .yield_op => try self.execYield(),
                .push_handler => try self.execPushHandler(),
                .pop_handler => try self.execPopHandler(),
                .raise => try self.execRaise(),
                .retry_op => try self.execRetry(),
                .push_self => try self.stack.push(self.allocator, self.currentFrame().?.self),
                .get_ivar => try self.execGetIvar(),
                .set_ivar => try self.execSetIvar(),
                .define_class => try self.execDefineClass(false),
                .define_module => try self.execDefineClass(true),
                .exec_class_body => try self.execClassBody(),
                .define_method => try self.execDefineMethod(),
                .define_singleton_on => try self.execDefineSingletonOn(),
                .push_constant => try self.execPushConstant(),
                .set_constant => try self.execSetConstant(),
                .push_scoped_constant => try self.execPushScopedConstant(),
                .push_class_var => try self.execPushClassVar(),
                .set_class_var => try self.execSetClassVar(),
                .push_global => try self.execPushGlobal(),
                .jump_if_arg_given => {
                    const param = self.readByte();
                    const target = self.readU32();
                    const missing = self.currentFrame().?.missing_args;
                    if (param >= 64 or missing & (@as(u64, 1) << @intCast(param)) == 0) self.ip = target;
                },
                .build_array => try self.execBuildArray(),
                .build_hash => try self.execBuildHash(),
                .build_range => try self.execBuildRange(),
                .append_splat => try self.execAppendSplat(),
                .spread_args => {
                    const list = switch (try self.stack.pop()) {
                        .array => |l| l,
                        else => return error.TypeMismatch,
                    };
                    for (list.items) |item| try self.stack.push(self.allocator, item);
                    self.spread_argc = list.items.len;
                },
                .bit_not => {
                    const a = try self.stack.pop();
                    if (a != .integer) return error.TypeMismatch;
                    try self.stack.push(self.allocator, .{ .integer = ~a.integer });
                },
                .mark_stack => {
                    const slot = self.readU16();
                    const height = self.stack.len() - self.currentFrame().?.bp;
                    try self.setLocal(self.allocator, slot, .{ .integer = @intCast(height) });
                },
                .reset_stack => {
                    const slot = self.readU16();
                    const height: usize = switch (self.getLocal(slot)) {
                        .integer => |h| @intCast(h),
                        else => return error.InvalidOpcode,
                    };
                    self.stack.items.shrinkRetainingCapacity(self.currentFrame().?.bp + height);
                },
                .destructure => try self.execDestructure(),
                .deconstruct => try self.execDeconstruct(false),
                .deconstruct_keys => try self.execDeconstruct(true),
                .match_length => try self.execMatchLength(),
                .match_key => try self.execMatchKey(),
                .hash_except => try self.execHashExcept(),
                .slice_array => try self.execSliceArray(),
                .break_block => try self.execBreakBlock(),
                .break_value => try self.execBreakValue(),
                .return_method => try self.execReturnMethod(),
                .set_global => try self.execSetGlobal(),
                // Unconditional jump: needed at runtime so `call`-compiled
                // function bodies (guarded by a `jump` over them; see
                // `compiler.zig`'s `compileDef`) are stepped over rather
                // than fallen into during ordinary top-level execution.
                .jump => self.ip = self.readU32(),
                .scope_hint => {
                    const idx = self.readPool();
                    self.scope_hint = self.chunk.constants.get(idx).string;
                    self.scope_hint_ip = self.ip;
                },
            }
        }
        return self.stack.pop() catch .{ .nil = {} };
    }
};

/// The VM's engine context for the built-in methods shared with the
/// tree-walker (see `builtins.zig` for the contract).
pub const VMContext = struct {
    /// Built-ins fail with the VM's errors.
    pub const Error = vm_error;
    /// The one object with special `to_s`/`inspect` text: `main`.
    pub const format_hooks = struct {
        /// `main` prints as `main`; every other object is left to the caller.
        pub fn writeObject(_: @This(), w: *std.Io.Writer, _: std.mem.Allocator, o: *value.Object, _: builtins.format.Mode) builtins.format.WriteError!bool {
            if (!VM.isMainObject(o)) return false;
            try w.writeAll("main");
            return true;
        }
    }{};

    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    vm: *VM,
    /// The frame the call's block was written in, for `callBlock`.
    block_env: ?usize,

    /// Run `block` as `yield` would, in a nested dispatch loop.
    pub fn callBlock(cx: *VMContext, block: *value.Closure, args: []const Value) vm_error!Value {
        return cx.vm.callBlock(block, cx.block_env orelse cx.vm.blockEnvOf(block), args);
    }

    /// Intern `buf` (freeing it), as every runtime string is.
    pub fn ownString(cx: *VMContext, buf: []u8) vm_error![]const u8 {
        defer cx.allocator.free(buf);
        return cx.vm.internString(buf);
    }

    /// `list` came from `cx.allocator`, the VM's collected heap, so it
    /// needs no registering: the collector finds it wherever it's held.
    pub fn adoptArray(_: *VMContext, list: *value.Array) vm_error!*value.Array {
        return list;
    }

    /// As `adoptArray`, for a Hash.
    pub fn adoptHash(_: *VMContext, table: *value.Hash) vm_error!*value.Hash {
        return table;
    }

    /// Raise a `class_name` exception with `message`: it leaves the
    /// built-in as `error.Unwind`, and `execute` raises it.
    pub fn raise(cx: *VMContext, class_name: []const u8, message: []const u8) vm_error {
        const exc = cx.vm.newException(try cx.vm.builtinClass(class_name), .{ .string = try cx.vm.internString(message) }) catch |err| return err;
        cx.vm.unwinding = exc;
        return error.Unwind;
    }
};

const vm_error = Error;

/// A call site's cached built-in (see `VM.callSharedBuiltin`).
const BuiltinCache = struct {
    kind: builtins.Kind,
    method: builtins.Method(VMContext),
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

/// Runs `vm`, expecting it to end with an uncaught `class_name` exception
/// saying `message`.
fn expectUncaught(vm: *VM, class_name: []const u8, message: []const u8) !void {
    try testing.expectError(error.UncaughtException, vm.run());
    const exc = vm.uncaught_exception;
    try testing.expect(exc == .object);
    try testing.expectEqualStrings(class_name, exc.object.class.name);
    try testing.expectEqualStrings(message, exc.object.ivars.get("@message").?.string);
}

fn emitOp(chunk: *Chunk, allocator: std.mem.Allocator, op: OpCode) !void {
    try chunk.code.append(allocator, @intFromEnum(op));
}

fn emitU16(chunk: *Chunk, allocator: std.mem.Allocator, v: u16) !void {
    try chunk.code.append(allocator, @intCast((v >> 8) & 0xff));
    try chunk.code.append(allocator, @intCast(v & 0xff));
}

fn emitU32(chunk: *Chunk, allocator: std.mem.Allocator, v: u32) !void {
    try emitU16(chunk, allocator, @intCast(v >> 16));
    try emitU16(chunk, allocator, @intCast(v & 0xffff));
}

fn emitByte(chunk: *Chunk, allocator: std.mem.Allocator, v: u8) !void {
    try chunk.code.append(allocator, v);
}

/// Patches a previously emitted (placeholder) u16 operand at byte offset
/// `pos` once its real value (typically a forward-referenced jump/handler
/// target) is known. Same technique `emitFunction`'s jump-guard uses
/// inline, factored out for exception-handling tests that patch more than
/// one forward reference.
fn patchU16At(chunk: *Chunk, pos: usize, v: u32) void {
    std.mem.writeInt(u32, chunk.code.items[pos..][0..4], v, .big);
}

const Instr = struct { op: OpCode, u16_operand: ?u32 = null, u8_operands: []const u8 = &.{} };

/// Compiles a bytecode body inline into `chunk` (guarded by a `jump` so it
/// isn't fallen into), returning the start ip callers wrap in their own
/// callable value (`UserFunction.bytecode_start` via `emitFunction`, or
/// `Closure.bytecode_start` via `makeClosure`).
fn emitBytecodeBody(chunk: *Chunk, allocator: std.mem.Allocator, body: []const Instr) !usize {
    try emitOp(chunk, allocator, .jump);
    const skip_operand = chunk.code.items.len;
    try emitU32(chunk, allocator, 0);

    const start_ip = chunk.code.items.len;
    for (body) |instr| {
        try emitOp(chunk, allocator, instr.op);
        if (instr.u16_operand) |v| {
            switch (instructions.operands(instr.op)[0]) {
                .u32, .pool => try emitU32(chunk, allocator, v),
                .u16 => try emitU16(chunk, allocator, @intCast(v)),
                .u8 => try emitByte(chunk, allocator, @intCast(v)),
            }
        }
        for (instr.u8_operands) |b| try emitByte(chunk, allocator, b);
    }

    patchU16At(chunk, skip_operand, @intCast(chunk.code.items.len));

    return start_ip;
}

/// Compiles a bytecode function body inline into `chunk`, returning its
/// constant-pool index. Lets `call`-opcode tests build a callable
/// `.function` value without going through `compiler.zig`.
fn emitFunction(
    chunk: *Chunk,
    allocator: std.mem.Allocator,
    name: []const u8,
    params: []const ast.ParameterNode,
    body: []const Instr,
) !u32 {
    const start_ip = try emitBytecodeBody(chunk, allocator, body);
    return chunk.constants.addFunction(allocator, .{
        .name = name,
        .params = params,
        .body = undefined,
        .bytecode_start = start_ip,
    });
}

/// Compiles a bytecode block body inline into `chunk`, returning a
/// `Closure` value (not owned by the constant pool — unlike functions,
/// blocks aren't deduped/pooled constants in this ISA slice; tests hold it
/// as a local and push it directly via `addConstantValue` or `execCall`).
/// Lets `yield`-opcode tests build a callable `.closure` block without
/// going through `compiler.zig`.
fn makeClosure(
    chunk: *Chunk,
    allocator: std.mem.Allocator,
    params: []const ast.ParameterNode,
    body: []const Instr,
) !value.Closure {
    const start_ip = try emitBytecodeBody(chunk, allocator, body);
    return .{ .params = params, .body = undefined, .env = undefined, .bytecode_start = start_ip };
}

fn positionalParam(name: []const u8) ast.ParameterNode {
    return .{ .loc = ast.Location.none(), .name = name, .default_value = null, .kind = .positional };
}

test "acceptance: push_const 1, push_const 2, add, pop runs to nil with 3 popped mid-flight" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const a = try chunk.constants.addInteger(gpa, 1);
    const b = try chunk.constants.addInteger(gpa, 2);

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, a);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, b);
    try emitOp(&chunk, gpa, .add);
    try emitOp(&chunk, gpa, .pop);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(Value{ .nil = {} }, result);
}

test "push_const, add: leaving the sum on the stack for an implicit return" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const a = try chunk.constants.addInteger(gpa, 1);
    const b = try chunk.constants.addInteger(gpa, 2);

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, a);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, b);
    try emitOp(&chunk, gpa, .add);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 3), result.integer);
}

test "return_op: pops and returns immediately, ignoring trailing bytecode" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const a = try chunk.constants.addInteger(gpa, 42);

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, a);
    try emitOp(&chunk, gpa, .return_op);
    try emitOp(&chunk, gpa, .push_nil); // unreachable

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 42), result.integer);
}

test "set_local then push_local round-trips through the same slot" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const c = try chunk.constants.addInteger(gpa, 9);

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, c);
    try emitOp(&chunk, gpa, .set_local);
    try emitU16(&chunk, gpa, 0);
    try emitOp(&chunk, gpa, .push_local);
    try emitU16(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 9), result.integer);
}

test "push_local on an unset slot yields nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try emitOp(&chunk, gpa, .push_local);
    try emitU16(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expect(result == .nil);
}

test "dup duplicates the top of stack" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const c = try chunk.constants.addInteger(gpa, 7);

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, c);
    try emitOp(&chunk, gpa, .dup);
    try emitOp(&chunk, gpa, .add);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 14), result.integer);
}

test "swap exchanges the top two values" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const a = try chunk.constants.addInteger(gpa, 10);
    const b = try chunk.constants.addInteger(gpa, 3);

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, a);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, b);
    try emitOp(&chunk, gpa, .swap);
    try emitOp(&chunk, gpa, .pop); // after swap, top is 10; pop discards it

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 3), result.integer);
}

test "pop on an empty stack reports StackUnderflow" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try emitOp(&chunk, gpa, .pop);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.StackUnderflow, vm.run());
}

test "add with fewer than two operands reports StackUnderflow" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const c = try chunk.constants.addInteger(gpa, 1);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, c);
    try emitOp(&chunk, gpa, .add);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.StackUnderflow, vm.run());
}

test "a raw byte with no matching OpCode tag reports InvalidOpcode" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try chunk.code.append(gpa, 0xff);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.InvalidOpcode, vm.run());
}

test "set_global then push_global round-trips a value through a global" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const forty_two = try chunk.constants.addInteger(gpa, 42);
    const name = try chunk.constants.addSymbol(gpa, "$answer");
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, forty_two);
    try emitOp(&chunk, gpa, .set_global);
    try emitU32(&chunk, gpa, name);
    try emitOp(&chunk, gpa, .push_global);
    try emitU32(&chunk, gpa, name);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectEqual(@as(i64, 42), (try vm.run()).integer);
    try testing.expectEqual(@as(i64, 42), vm.globals.get("$answer").?.integer);
}

test "push_global of a never-assigned global pushes nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const name = try chunk.constants.addSymbol(gpa, "$unset");
    try emitOp(&chunk, gpa, .push_global);
    try emitU32(&chunk, gpa, name);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expect((try vm.run()) == .nil);
}

test "a global set inside a function is visible after it returns" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const seven = try chunk.constants.addInteger(gpa, 7);
    const name = try chunk.constants.addSymbol(gpa, "$g");
    // def f; $g = 7; end
    const f_idx = try emitFunction(&chunk, gpa, "f", &.{}, &.{
        .{ .op = .push_const, .u16_operand = seven },
        .{ .op = .dup },
        .{ .op = .set_global, .u16_operand = name },
        .{ .op = .return_op },
    });
    // f(); $g
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, f_idx);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 0);
    try emitByte(&chunk, gpa, 0);
    try emitOp(&chunk, gpa, .pop);
    try emitOp(&chunk, gpa, .push_global);
    try emitU32(&chunk, gpa, name);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectEqual(@as(i64, 7), (try vm.run()).integer);
}

test "$0 and $PROGRAM_NAME read program_name, or nil without one" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const zero = try chunk.constants.addSymbol(gpa, "$0");
    const program_name = try chunk.constants.addSymbol(gpa, "$PROGRAM_NAME");
    try emitOp(&chunk, gpa, .push_global);
    try emitU32(&chunk, gpa, zero);
    try emitOp(&chunk, gpa, .pop);
    try emitOp(&chunk, gpa, .push_global);
    try emitU32(&chunk, gpa, program_name);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    {
        var vm = try VM.init(gpa, &chunk, &discard.writer);
        defer vm.deinit();
        try testing.expect((try vm.run()) == .nil);
    }
    {
        var vm = try VM.init(gpa, &chunk, &discard.writer);
        defer vm.deinit();
        vm.program_name = "script.fola";
        try testing.expectEqualStrings("script.fola", (try vm.run()).string);
    }
}

test "running on an empty chunk returns nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(Value{ .nil = {} }, result);
}

test "pushFrame: captures the current stack depth as bp" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.stack.push(vm.allocator, .{ .integer = 1 });
    try vm.stack.push(vm.allocator, .{ .integer = 2 });
    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });

    try testing.expectEqual(@as(usize, 2), vm.currentFrame().?.bp);
}

test "popFrame: returns the frame and restores stack depth to its bp" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.stack.push(vm.allocator, .{ .integer = 1 });
    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.stack.push(vm.allocator, .{ .integer = 2 });
    try vm.stack.push(vm.allocator, .{ .integer = 3 });

    const popped = try vm.popFrame();
    try testing.expectEqual(@as(usize, 1), popped.bp);
    try testing.expectEqual(@as(usize, 1), vm.stack.len());
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
}

test "popFrame: underflow on an empty frame stack" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.FrameUnderflow, vm.popFrame());
}

test "getLocal: an unwritten slot within the current frame reads as nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try testing.expect(vm.getLocal(0) == .nil);
}

test "setLocal/getLocal: round-trips a value through the current frame" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.setLocal(vm.allocator, 0, .{ .integer = 42 });

    try testing.expectEqual(@as(i64, 42), vm.getLocal(0).integer);
}

test "setLocal: writing a slot past the stack depth pads intervening slots with nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.setLocal(vm.allocator, 2, .{ .integer = 9 });

    try testing.expectEqual(@as(usize, 3), vm.stack.len());
    try testing.expect(vm.getLocal(0) == .nil);
    try testing.expect(vm.getLocal(1) == .nil);
    try testing.expectEqual(@as(i64, 9), vm.getLocal(2).integer);
}

test "execGetLocal/execSetLocal: GET_LOCAL/SET_LOCAL opcode semantics" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });

    // SET_LOCAL 0: push a value, then pop it into local slot 0.
    try vm.stack.push(vm.allocator, .{ .integer = 7 });
    try vm.execSetLocal(vm.allocator, 0);
    try testing.expectEqual(@as(usize, 1), vm.stack.len());
    try testing.expectEqual(@as(i64, 7), vm.getLocal(0).integer);

    // GET_LOCAL 0: push local slot 0 back onto the operand stack.
    try vm.execGetLocal(vm.allocator, 0);
    try testing.expectEqual(@as(usize, 2), vm.stack.len());
    try testing.expectEqual(@as(i64, 7), (try vm.stack.pop()).integer);
}

test "nested calls: each frame's locals are isolated from its caller's" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    // Caller frame: local 0 = 100.
    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.setLocal(vm.allocator, 0, .{ .integer = 100 });

    // Callee frame (simulating a nested call): local 0 = 999 must not
    // clobber the caller's local 0.
    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.setLocal(vm.allocator, 0, .{ .integer = 999 });
    try testing.expectEqual(@as(i64, 999), vm.getLocal(0).integer);

    _ = try vm.popFrame();
    try testing.expectEqual(@as(i64, 100), vm.getLocal(0).integer);
}

test "nested calls: three levels deep push/pop correctly and isolate locals" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.setLocal(vm.allocator, 0, .{ .integer = 1 });

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.setLocal(vm.allocator, 0, .{ .integer = 2 });

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.setLocal(vm.allocator, 0, .{ .integer = 3 });
    try testing.expectEqual(@as(usize, 3), vm.frames.items.len);
    try testing.expectEqual(@as(i64, 3), vm.getLocal(0).integer);

    _ = try vm.popFrame();
    try testing.expectEqual(@as(i64, 2), vm.getLocal(0).integer);

    _ = try vm.popFrame();
    try testing.expectEqual(@as(i64, 1), vm.getLocal(0).integer);

    _ = try vm.popFrame();
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
}

test "pushFrame: carries function, block, and self through to the frame" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    var func = value.UserFunction{ .name = "f", .params = &.{}, .body = undefined };
    var closure = value.Closure{ .params = &.{}, .body = undefined, .env = undefined };
    const self_val = Value{ .integer = 5 };

    try vm.pushFrame(vm.allocator, &func, &closure, self_val);

    const frame = vm.currentFrame().?;
    try testing.expectEqual(&func, frame.function.?);
    try testing.expectEqual(&closure, frame.block.?);
    try testing.expectEqual(@as(i64, 5), frame.self.integer);
}

test "getLocal/setLocal: NoActiveFrame when no frame is pushed" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expect(vm.getLocal(0) == .nil);
    try testing.expectError(error.NoActiveFrame, vm.setLocal(vm.allocator, 0, .{ .integer = 1 }));
}

//------------------------------------------------------------------------------
// call / return_op
//------------------------------------------------------------------------------

test "call: zero-arity function returns its constant body value" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const forty_two = try chunk.constants.addInteger(gpa, 42);
    const func_idx = try emitFunction(&chunk, gpa, "answer", &.{}, &.{
        .{ .op = .push_const, .u16_operand = forty_two },
        .{ .op = .return_op },
    });

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, func_idx);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 0); // argc
    try emitByte(&chunk, gpa, 0); // has_block

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 42), result.integer);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
}

test "acceptance: def add(a, b); a + b; end; add(3, 4) returns 7 and resumes the caller" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const params = [_]ast.ParameterNode{ positionalParam("a"), positionalParam("b") };
    const func_idx = try emitFunction(&chunk, gpa, "add", &params, &.{
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .push_local, .u16_operand = 1 },
        .{ .op = .add },
        .{ .op = .return_op },
    });

    const three = try chunk.constants.addInteger(gpa, 3);
    const four = try chunk.constants.addInteger(gpa, 4);
    const hundred = try chunk.constants.addInteger(gpa, 100);

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, func_idx);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, three);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, four);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 2); // argc
    try emitByte(&chunk, gpa, 0); // has_block
    // Prove the caller resumes right after the call (rather than the VM
    // just returning the callee's value straight out of `run`) by using
    // the result in one more instruction.
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, hundred);
    try emitOp(&chunk, gpa, .add);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 107), result.integer);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
}

test "call: a call from inside a function body nests correctly (various arities)" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const add_params = [_]ast.ParameterNode{ positionalParam("a"), positionalParam("b") };
    const add_idx = try emitFunction(&chunk, gpa, "add", &add_params, &.{
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .push_local, .u16_operand = 1 },
        .{ .op = .add },
        .{ .op = .return_op },
    });

    // double(x) = add(x, x) -- a one-arg function whose body itself calls
    // the two-arg `add`, exercising nested frames and mixed arities.
    const double_params = [_]ast.ParameterNode{positionalParam("x")};
    const double_idx = try emitFunction(&chunk, gpa, "double", &double_params, &.{
        .{ .op = .push_const, .u16_operand = add_idx },
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .call, .u8_operands = &.{ 2, 0 } },
        .{ .op = .return_op },
    });

    const five = try chunk.constants.addInteger(gpa, 5);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, double_idx);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, five);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 1); // argc
    try emitByte(&chunk, gpa, 0); // has_block

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 10), result.integer);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
}

test "call: argc mismatched against the callee's declared arity raises ArgumentError" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const params = [_]ast.ParameterNode{ positionalParam("a"), positionalParam("b") };
    const func_idx = try emitFunction(&chunk, gpa, "add", &params, &.{
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .push_local, .u16_operand = 1 },
        .{ .op = .add },
        .{ .op = .return_op },
    });

    const one = try chunk.constants.addInteger(gpa, 1);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, func_idx);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, one);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 1); // argc: only 1, but add wants 2
    try emitByte(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try expectUncaught(&vm, "ArgumentError", "wrong number of arguments (given 1, expected 2)");
}

test "call: calling a non-function value raises TypeError" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const five = try chunk.constants.addInteger(gpa, 5);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, five);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 0);
    try emitByte(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try expectUncaught(&vm, "TypeError", "type mismatch");
}

test "call: self is inherited from the caller's frame (receiver binding)" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const func_idx = try chunk.constants.addFunction(gpa, .{
        .name = "whoami",
        .params = &.{},
        .body = undefined,
        .bytecode_start = 0,
    });
    // The two operand bytes `execCall` reads (argc, has_block); its opcode
    // byte is assumed already consumed by `run`'s dispatch, so this drives
    // `execCall` directly rather than going through a full `.call` opcode.
    try chunk.code.append(gpa, 0);
    try chunk.code.append(gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .integer = 99 });
    try vm.stack.push(vm.allocator, chunk.constants.get(func_idx));
    try vm.execCall();

    try testing.expectEqual(@as(i64, 99), vm.currentFrame().?.self.integer);
}

test "call: has_block=1 pops a trailing closure and threads it into the callee's frame.block" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const func_idx = try chunk.constants.addFunction(gpa, .{
        .name = "f",
        .params = &.{},
        .body = undefined,
        .bytecode_start = 0,
    });
    // The three operand bytes `execCall` reads (argc, has_block); its
    // opcode byte is assumed already consumed, same pattern as the
    // self-binding test above.
    try chunk.code.append(gpa, 0); // argc
    try chunk.code.append(gpa, 1); // has_block

    var closure = value.Closure{ .params = &.{}, .body = undefined, .env = undefined };

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.stack.push(vm.allocator, chunk.constants.get(func_idx));
    try vm.stack.push(vm.allocator, .{ .closure = &closure });
    try vm.execCall();

    try testing.expectEqual(&closure, vm.currentFrame().?.block.?);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
}

test "call: has_block=0 leaves the callee's frame.block unset" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const func_idx = try chunk.constants.addFunction(gpa, .{
        .name = "f",
        .params = &.{},
        .body = undefined,
        .bytecode_start = 0,
    });
    try chunk.code.append(gpa, 0); // argc
    try chunk.code.append(gpa, 0); // has_block

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.stack.push(vm.allocator, chunk.constants.get(func_idx));
    try vm.execCall();

    try testing.expectEqual(@as(?*value.Closure, null), vm.currentFrame().?.block);
}

//------------------------------------------------------------------------------
// call_method: puts/print
//------------------------------------------------------------------------------

test "call_method: puts writes each arg on its own line and returns nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const name_idx = try chunk.constants.addSymbol(gpa, "puts");
    const seven = try chunk.constants.addInteger(gpa, 7);
    const hi = try chunk.constants.addString(gpa, "hi");

    try emitOp(&chunk, gpa, .push_self);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, seven);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, hi);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 2); // argc

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var vm = try VM.init(gpa, &chunk, &out.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expect(result == .nil);
    try testing.expectEqualStrings("7\nhi\n", out.written());
}

test "call_method: an unimplemented method name raises NoMethodError, naming main for an implicit self" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const name_idx = try chunk.constants.addSymbol(gpa, "frobnicate");

    try emitOp(&chunk, gpa, .push_self);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, instructions.IMPLICIT_SELF); // argc 0, receiver-less

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try expectUncaught(&vm, "NoMethodError", "undefined method 'frobnicate' for main");
}

//------------------------------------------------------------------------------
// call_method: method dispatch (issue #11)
//------------------------------------------------------------------------------

/// Appends `v` to `chunk`'s constant pool directly (bypassing the
/// type-specific `add*` helpers, none of which accept `.object`/`.class`
/// values), returning its index for use with `push_const`.
fn addConstantValue(chunk: *Chunk, allocator: std.mem.Allocator, v: Value) !u32 {
    const idx: u32 = @intCast(chunk.constants.items.items.len);
    try chunk.constants.items.append(allocator, v);
    return idx;
}

test "call_method: dispatches to a method defined directly on the receiver's class, binding self" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    // greet() = self
    const greet_idx = try emitFunction(&chunk, gpa, "greet", &.{}, &.{
        .{ .op = .push_self },
        .{ .op = .return_op },
    });

    // The class's method table only borrows this function (it's owned by
    // `chunk.constants`, which frees it), so tear down just the map itself
    // (`class_obj.deinit` would double-free it, assuming ownership).
    var class_obj = value.Class{ .name = "Widget" };
    defer class_obj.methods.deinit(gpa);
    try class_obj.methods.put(gpa, "greet", chunk.constants.get(greet_idx).function);

    var obj = value.Object{ .class = &class_obj };
    defer obj.deinit(gpa);
    const obj_idx = try addConstantValue(&chunk, gpa, .{ .object = &obj });

    const name_idx = try chunk.constants.addSymbol(gpa, "greet");
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, obj_idx);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0); // argc

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(&obj, result.object);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
}

test "call_method: walks the superclass chain when the method isn't on the receiver's own class" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const forty_two = try chunk.constants.addInteger(gpa, 42);
    const answer_idx = try emitFunction(&chunk, gpa, "answer", &.{}, &.{
        .{ .op = .push_const, .u16_operand = forty_two },
        .{ .op = .return_op },
    });

    // See the borrowed-function note above: skip the owning `deinit`.
    var base = value.Class{ .name = "Base" };
    defer base.methods.deinit(gpa);
    try base.methods.put(gpa, "answer", chunk.constants.get(answer_idx).function);

    var derived = value.Class{ .name = "Derived", .superclass = &base };

    var obj = value.Object{ .class = &derived };
    defer obj.deinit(gpa);
    const obj_idx = try addConstantValue(&chunk, gpa, .{ .object = &obj });

    const name_idx = try chunk.constants.addSymbol(gpa, "answer");
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, obj_idx);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 42), result.integer);
}

test "call_method: resolves methods contributed by an included module" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const nine = try chunk.constants.addInteger(gpa, 9);
    const speak_idx = try emitFunction(&chunk, gpa, "speak", &.{}, &.{
        .{ .op = .push_const, .u16_operand = nine },
        .{ .op = .return_op },
    });

    // See the borrowed-function note above: skip the owning `deinit`.
    var greeting_module = value.Class{ .name = "Greeting", .is_module = true };
    defer greeting_module.methods.deinit(gpa);
    try greeting_module.methods.put(gpa, "speak", chunk.constants.get(speak_idx).function);

    var class_obj = value.Class{ .name = "Widget" };
    defer class_obj.included_modules.deinit(gpa);
    try class_obj.included_modules.append(gpa, &greeting_module);

    var obj = value.Object{ .class = &class_obj };
    defer obj.deinit(gpa);
    const obj_idx = try addConstantValue(&chunk, gpa, .{ .object = &obj });

    const name_idx = try chunk.constants.addSymbol(gpa, "speak");
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, obj_idx);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 9), result.integer);
}

test "call_method: a .class receiver dispatches through singleton methods, walking the superclass chain" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const five = try chunk.constants.addInteger(gpa, 5);
    const create_idx = try emitFunction(&chunk, gpa, "create", &.{}, &.{
        .{ .op = .push_const, .u16_operand = five },
        .{ .op = .return_op },
    });

    // See the borrowed-function note above: skip the owning `deinit`.
    var parent = value.Class{ .name = "Parent" };
    defer parent.singleton_methods.deinit(gpa);
    try parent.singleton_methods.put(gpa, "create", chunk.constants.get(create_idx).function);

    var child = value.Class{ .name = "Child", .superclass = &parent };
    const class_idx = try addConstantValue(&chunk, gpa, .{ .class = &child });

    const name_idx = try chunk.constants.addSymbol(gpa, "create");
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, class_idx);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 5), result.integer);
}

test "call_method: falls back to method_missing, prepending the missing method's name" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    // method_missing(name) = name
    const params = [_]ast.ParameterNode{positionalParam("name")};
    const missing_idx = try emitFunction(&chunk, gpa, "method_missing", &params, &.{
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .return_op },
    });

    // See the borrowed-function note above: skip the owning `deinit`.
    var class_obj = value.Class{ .name = "Ghost" };
    defer class_obj.methods.deinit(gpa);
    try class_obj.methods.put(gpa, "method_missing", chunk.constants.get(missing_idx).function);

    var obj = value.Object{ .class = &class_obj };
    defer obj.deinit(gpa);
    const obj_idx = try addConstantValue(&chunk, gpa, .{ .object = &obj });

    const name_idx = try chunk.constants.addSymbol(gpa, "mystery");
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, obj_idx);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0); // argc: 0 real args; method_missing still gets the name

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqualStrings("mystery", result.symbol);
}

test "call_method: no method and no method_missing raises NoMethodError" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_obj = value.Class{ .name = "Empty" };
    defer class_obj.deinit(gpa);

    var obj = value.Object{ .class = &class_obj };
    defer obj.deinit(gpa);
    const obj_idx = try addConstantValue(&chunk, gpa, .{ .object = &obj });

    const name_idx = try chunk.constants.addSymbol(gpa, "nope");
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, obj_idx);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try expectUncaught(&vm, "NoMethodError", "undefined method 'nope' for an instance of Empty");
}

//------------------------------------------------------------------------------
// yield / return_block: block execution (issue #11)
//------------------------------------------------------------------------------

test "yield: invokes the passed block with its args, resuming the caller after return_block" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    // each_like(n) = yield n
    const params = [_]ast.ParameterNode{positionalParam("n")};
    const each_like_idx = try emitFunction(&chunk, gpa, "each_like", &params, &.{
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .yield_op, .u8_operands = &.{1} },
        .{ .op = .return_op },
    });

    // { |x| x + 1 }
    const one = try chunk.constants.addInteger(gpa, 1);
    const block_params = [_]ast.ParameterNode{positionalParam("x")};
    var closure = try makeClosure(&chunk, gpa, &block_params, &.{
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .push_const, .u16_operand = one },
        .{ .op = .add },
        .{ .op = .return_block },
    });
    const closure_idx = try addConstantValue(&chunk, gpa, .{ .closure = &closure });

    const five = try chunk.constants.addInteger(gpa, 5);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, each_like_idx);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, five);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, closure_idx);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 1); // argc
    try emitByte(&chunk, gpa, 1); // has_block

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 6), result.integer);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
}

test "yield: a block frame inherits self from the yielding frame" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try chunk.code.append(gpa, 0); // argc for the directly-invoked yield_op

    var closure = try makeClosure(&chunk, gpa, &.{}, &.{
        .{ .op = .push_self },
        .{ .op = .return_block },
    });

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    // The two operand bytes `execYield` reads (argc); its opcode byte is
    // assumed already consumed, same pattern as `execCall`'s direct-drive
    // tests above.
    try vm.pushFrame(vm.allocator, null, &closure, .{ .integer = 42 });
    try vm.execYield();

    try testing.expectEqual(@as(i64, 42), vm.currentFrame().?.self.integer);
    try testing.expectEqual(&closure, vm.currentFrame().?.closure.?);
}

test "yield: with no block passed to the current call raises LocalJumpError" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const no_block_idx = try emitFunction(&chunk, gpa, "no_block", &.{}, &.{
        .{ .op = .yield_op, .u8_operands = &.{0} },
        .{ .op = .return_op },
    });

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, no_block_idx);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 0); // argc
    try emitByte(&chunk, gpa, 0); // has_block

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try expectUncaught(&vm, "LocalJumpError", "no block given (yield)");
}

test "yield: like a Ruby block, missing args read as nil and extra args are dropped" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const one = try chunk.constants.addInteger(gpa, 1);
    const two = try chunk.constants.addInteger(gpa, 2);
    const three = try chunk.constants.addInteger(gpa, 3);

    // too_few() = yield (0 args); too_many() = yield 1, 2, 3
    const too_few_idx = try emitFunction(&chunk, gpa, "too_few", &.{}, &.{
        .{ .op = .yield_op, .u8_operands = &.{0} },
        .{ .op = .return_op },
    });
    const too_many_idx = try emitFunction(&chunk, gpa, "too_many", &.{}, &.{
        .{ .op = .push_const, .u16_operand = one },
        .{ .op = .push_const, .u16_operand = two },
        .{ .op = .push_const, .u16_operand = three },
        .{ .op = .yield_op, .u8_operands = &.{3} },
        .{ .op = .return_op },
    });

    // { |x, y| x == nil } and { |x, y| y }
    const block_params = [_]ast.ParameterNode{ positionalParam("x"), positionalParam("y") };
    var x_is_nil = try makeClosure(&chunk, gpa, &block_params, &.{
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .push_nil },
        .{ .op = .eq },
        .{ .op = .return_block },
    });
    var second = try makeClosure(&chunk, gpa, &block_params, &.{
        .{ .op = .push_local, .u16_operand = 1 },
        .{ .op = .return_block },
    });
    const x_is_nil_idx = try addConstantValue(&chunk, gpa, .{ .closure = &x_is_nil });
    const second_idx = try addConstantValue(&chunk, gpa, .{ .closure = &second });

    // (too_few { |x, y| x == nil }) && (too_many { |x, y| y } == 2)
    for ([_][2]u32{ .{ too_few_idx, x_is_nil_idx }, .{ too_many_idx, second_idx } }) |pair| {
        try emitOp(&chunk, gpa, .push_const);
        try emitU32(&chunk, gpa, pair[0]);
        try emitOp(&chunk, gpa, .push_const);
        try emitU32(&chunk, gpa, pair[1]);
        try emitOp(&chunk, gpa, .call);
        try emitByte(&chunk, gpa, 0); // argc
        try emitByte(&chunk, gpa, 1); // has_block
    }
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, two);
    try emitOp(&chunk, gpa, .eq);
    try emitOp(&chunk, gpa, .and_op);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expect(result.boolean);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
}

test "yield: a nested yield inside a block body resolves to the same block (not NoBlockGiven)" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try chunk.code.append(gpa, 0); // argc for the directly-invoked outer yield_op

    // outer's block body: `yield` (0 args), i.e. a block that itself yields
    // to whatever block is in scope -- which must still be `outer`'s own
    // block, propagated into the block frame by `execYield`.
    var closure = try makeClosure(&chunk, gpa, &.{}, &.{
        .{ .op = .yield_op, .u8_operands = &.{0} },
        .{ .op = .return_block },
    });

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, &closure, .{ .nil = {} });
    try vm.execYield();

    // The pushed block frame must carry the same block forward, so a
    // `yield` inside its body doesn't immediately fail with NoBlockGiven.
    try testing.expectEqual(&closure, vm.currentFrame().?.block.?);
}

//------------------------------------------------------------------------------
// push_handler / pop_handler / raise / retry: exception handling (issue #11)
//------------------------------------------------------------------------------

test "push_handler: records the handler's class, target, and current stack/frame depths" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_obj = value.Class{ .name = "MyError" };
    const class_idx = try addConstantValue(&chunk, gpa, .{ .class = &class_obj });

    // The three operand bytes `execPushHandler` reads (class_idx,
    // handler_ip); its opcode byte is assumed already consumed, same
    // pattern as `execCall`'s direct-drive tests.
    try emitU32(&chunk, gpa, class_idx);
    try emitU32(&chunk, gpa, 42); // handler_ip

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.stack.push(vm.allocator, .{ .integer = 1 });
    try vm.execPushHandler();

    try testing.expectEqual(@as(usize, 1), vm.handlers.items.len);
    const handler = vm.handlers.items[0];
    try testing.expectEqual(&class_obj, handler.class.?);
    try testing.expectEqual(@as(usize, 42), handler.handler_ip);
    try testing.expectEqual(@as(usize, 8), handler.retry_ip); // right after the 8 operand bytes
    try testing.expectEqual(@as(usize, 1), handler.stack_len);
    try testing.expectEqual(@as(usize, 1), handler.frame_len);
}

test "push_handler: VM.CATCH_ALL_CLASS records a null (match-anything) class" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try emitU32(&chunk, gpa, VM.CATCH_ALL_CLASS);
    try emitU32(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.execPushHandler();

    try testing.expectEqual(@as(?*value.Class, null), vm.handlers.items[0].class);
}

test "pop_handler: discards the innermost handler" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.handlers.append(vm.allocator, .{ .class = null, .handler_ip = 0, .retry_ip = 0, .stack_len = 0, .frame_len = 0 });
    try vm.execPopHandler();

    try testing.expectEqual(@as(usize, 0), vm.handlers.items.len);
}

test "pop_handler: with no handler on the stack reports HandlerUnderflow" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.HandlerUnderflow, vm.execPopHandler());
}

test "raise: a matching handler unwinds the stack, pushes the exception, and jumps ip" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_obj = value.Class{ .name = "MyError" };
    var obj = value.Object{ .class = &class_obj };
// The VM records where it was raised in its ivars, on its heap.

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.handlers.append(vm.allocator, .{ .class = &class_obj, .handler_ip = 99, .retry_ip = 1, .stack_len = 0, .frame_len = 1 });
    try vm.stack.push(vm.allocator, .{ .integer = 111 }); // junk left on the protected region's stack
    try vm.stack.push(vm.allocator, .{ .object = &obj }); // the raised value

    try vm.execRaise();

    try testing.expectEqual(@as(usize, 99), vm.ip);
    try testing.expectEqual(@as(usize, 0), vm.handlers.items.len); // the matched handler is consumed
    try testing.expectEqual(@as(usize, 1), vm.stack.len()); // unwound past the junk, exception re-pushed
    try testing.expectEqual(&obj, (try vm.stack.pop()).object);
}

test "raise: a handler's class also matches the raised object's subclasses" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var base = value.Class{ .name = "StandardError" };
    var derived = value.Class{ .name = "MyError", .superclass = &base };
    var obj = value.Object{ .class = &derived };
// The VM records where it was raised in its ivars, on its heap.

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.handlers.append(vm.allocator, .{ .class = &base, .handler_ip = 7, .retry_ip = 1, .stack_len = 0, .frame_len = 1 });
    try vm.stack.push(vm.allocator, .{ .object = &obj });

    try vm.execRaise();

    try testing.expectEqual(@as(usize, 7), vm.ip);
}

test "raise: skips a non-matching handler, discarding it, and matches an outer one" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_a = value.Class{ .name = "ClassA" };
    var class_b = value.Class{ .name = "ClassB" };
    var obj = value.Object{ .class = &class_b };
// The VM records where it was raised in its ivars, on its heap.

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    // Pushed in reverse source order: `rescue ClassB` (outer, written
    // second) first, then `rescue ClassA` (written first) on top, so
    // `ClassA`'s clause is tried first — matching `instructions.zig`'s
    // documented `push_handler` convention.
    try vm.handlers.append(vm.allocator, .{ .class = &class_b, .handler_ip = 20, .retry_ip = 1, .stack_len = 0, .frame_len = 1 });
    try vm.handlers.append(vm.allocator, .{ .class = &class_a, .handler_ip = 10, .retry_ip = 1, .stack_len = 0, .frame_len = 1 });
    try vm.stack.push(vm.allocator, .{ .object = &obj });

    try vm.execRaise();

    try testing.expectEqual(@as(usize, 20), vm.ip); // ClassA's clause didn't match and was discarded
    try testing.expectEqual(@as(usize, 0), vm.handlers.items.len);
}

test "raise: with no matching handler reports UncaughtException and records the value" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_obj = value.Class{ .name = "MyError" };
    var other_class = value.Class{ .name = "OtherError" };
    var obj = value.Object{ .class = &other_class };
// The VM records where it was raised in its ivars, on its heap.

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.handlers.append(vm.allocator, .{ .class = &class_obj, .handler_ip = 5, .retry_ip = 1, .stack_len = 0, .frame_len = 1 });
    try vm.stack.push(vm.allocator, .{ .object = &obj });

    try testing.expectError(error.UncaughtException, vm.execRaise());

    try testing.expectEqual(@as(usize, 0), vm.handlers.items.len);
    try testing.expectEqual(&obj, vm.uncaught_exception.object);
}

test "retry: restores the handler's snapshot depths, re-registers it, and jumps to retry_ip" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.stack.push(vm.allocator, .{ .integer = 1 });
    try vm.stack.push(vm.allocator, .{ .integer = 2 }); // pushed after the handler snapshot below

    vm.active_handler = .{ .class = null, .handler_ip = 50, .retry_ip = 3, .stack_len = 1, .frame_len = 1 };

    try vm.execRetry();

    try testing.expectEqual(@as(usize, 3), vm.ip);
    try testing.expectEqual(@as(usize, 1), vm.stack.len());
    try testing.expectEqual(@as(usize, 1), vm.handlers.items.len);
    try testing.expectEqual(@as(usize, 50), vm.handlers.items[0].handler_ip);
}

test "retry: outside a handler body reports InvalidRetry" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.InvalidRetry, vm.execRetry());
}

test "acceptance: begin/raise/rescue by exception class, end to end through run()" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_obj = value.Class{ .name = "MyError" };
    const class_idx = try addConstantValue(&chunk, gpa, .{ .class = &class_obj });
    var obj = value.Object{ .class = &class_obj };
// The VM records where it was raised in its ivars, on its heap.
    const obj_idx = try addConstantValue(&chunk, gpa, .{ .object = &obj });
    const answer = try chunk.constants.addInteger(gpa, 42);

    try emitOp(&chunk, gpa, .push_handler);
    try emitU32(&chunk, gpa, class_idx);
    const handler_ip_operand = chunk.code.items.len;
    try emitU32(&chunk, gpa, 0); // placeholder, patched below

    // Protected region: unconditionally raises `obj`.
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, obj_idx);
    try emitOp(&chunk, gpa, .raise);

    const handler_ip: u32 = @intCast(chunk.code.items.len);
    patchU16At(&chunk, handler_ip_operand, handler_ip);

    // Handler body: discard the caught exception, produce 42.
    try emitOp(&chunk, gpa, .pop);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, answer);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 42), result.integer);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
    try testing.expectEqual(@as(usize, 0), vm.handlers.items.len);
}

test "acceptance: an ensure body (a catch-all push_handler + duplicated code) runs on normal completion" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const one = try chunk.constants.addInteger(gpa, 1);
    const ten = try chunk.constants.addInteger(gpa, 10);

    try emitOp(&chunk, gpa, .push_handler);
    try emitU32(&chunk, gpa, VM.CATCH_ALL_CLASS);
    try emitU32(&chunk, gpa, 0); // never reached: nothing raises in this test

    // Protected region: just a value, no exception.
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, one);
    try emitOp(&chunk, gpa, .pop_handler);

    // The `ensure` body, inlined on the normal-completion path (see
    // `instructions.zig`'s `push_handler` doc comment): adds 10 to prove
    // it ran, regardless of the (unmatched) protected-region value.
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, ten);
    try emitOp(&chunk, gpa, .add);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 11), result.integer);
}

test "acceptance: an ensure body still runs when its exception propagates past it to an outer rescue" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_x = value.Class{ .name = "ClassX" };
    const class_x_idx = try addConstantValue(&chunk, gpa, .{ .class = &class_x });
    var obj_x = value.Object{ .class = &class_x };
// The VM records where it was raised in its ivars, on its heap.
    const obj_x_idx = try addConstantValue(&chunk, gpa, .{ .object = &obj_x });
    const ran_marker = try chunk.constants.addString(gpa, "ensure ran");
    const puts_idx = try chunk.constants.addSymbol(gpa, "puts");
    const answer = try chunk.constants.addInteger(gpa, 42);

    // Outer handler: catches ClassX specifically.
    try emitOp(&chunk, gpa, .push_handler);
    try emitU32(&chunk, gpa, class_x_idx);
    const outer_handler_operand = chunk.code.items.len;
    try emitU32(&chunk, gpa, 0);

    // Inner "ensure" handler: catches everything, runs the ensure body,
    // then re-raises to let the outer handler above take over.
    try emitOp(&chunk, gpa, .push_handler);
    try emitU32(&chunk, gpa, VM.CATCH_ALL_CLASS);
    const ensure_handler_operand = chunk.code.items.len;
    try emitU32(&chunk, gpa, 0);

    // Protected region: unconditionally raises a ClassX instance.
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, obj_x_idx);
    try emitOp(&chunk, gpa, .raise);

    const ensure_handler_ip: u32 = @intCast(chunk.code.items.len);
    patchU16At(&chunk, ensure_handler_operand, ensure_handler_ip);

    // Ensure body: `puts "ensure ran"` — a side effect on the VM's writer,
    // deliberately not the operand stack/locals, since propagating on to
    // the outer handler truncates the stack straight back down to *its*
    // entry depth (see `execRaise`), which would wipe out anything the
    // ensure body left there. Then re-raise the same exception (still on
    // top of stack, untouched by `puts`) to keep propagating outward.
    try emitOp(&chunk, gpa, .push_self);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, ran_marker);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, puts_idx);
    try emitByte(&chunk, gpa, 1); // argc
    try emitOp(&chunk, gpa, .pop); // discard puts's nil return
    try emitOp(&chunk, gpa, .raise);

    const outer_handler_ip: u16 = @intCast(chunk.code.items.len);
    patchU16At(&chunk, outer_handler_operand, outer_handler_ip);

    // Outer handler body: discard the exception, produce 42.
    try emitOp(&chunk, gpa, .pop);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, answer);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var vm = try VM.init(gpa, &chunk, &out.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 42), result.integer);
    try testing.expectEqualStrings("ensure ran\n", out.written());
    try testing.expectEqual(@as(usize, 0), vm.handlers.items.len);
}

test "acceptance: retry re-executes the protected region, and the second attempt succeeds" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_obj = value.Class{ .name = "MyError" };
    var obj = value.Object{ .class = &class_obj };
// The VM records where it was raised in its ivars, on its heap.
    const obj_idx = try addConstantValue(&chunk, gpa, .{ .object = &obj });

    // fail() = raise obj -- what local 0 (the "action") initially holds.
    const fail_idx = try emitFunction(&chunk, gpa, "fail", &.{}, &.{
        .{ .op = .push_const, .u16_operand = obj_idx },
        .{ .op = .raise },
    });
    // succeed() = 99 -- what the handler swaps local 0 to before retrying.
    const ninety_nine = try chunk.constants.addInteger(gpa, 99);
    const succeed_idx = try emitFunction(&chunk, gpa, "succeed", &.{}, &.{
        .{ .op = .push_const, .u16_operand = ninety_nine },
        .{ .op = .return_op },
    });

    // local 0 = fail, initially.
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, fail_idx);
    try emitOp(&chunk, gpa, .set_local);
    try emitU16(&chunk, gpa, 0);

    try emitOp(&chunk, gpa, .push_handler);
    try emitU32(&chunk, gpa, VM.CATCH_ALL_CLASS);
    const handler_operand = chunk.code.items.len;
    try emitU32(&chunk, gpa, 0);

    // Protected region: call whatever action local 0 currently holds.
    // `retry` jumps back to exactly here, so the second pass reads
    // whatever the handler body just stored into local 0.
    try emitOp(&chunk, gpa, .push_local);
    try emitU16(&chunk, gpa, 0);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 0); // argc
    try emitByte(&chunk, gpa, 0); // has_block
    try emitOp(&chunk, gpa, .pop_handler);
    try emitOp(&chunk, gpa, .jump);
    const after_operand = chunk.code.items.len;
    try emitU32(&chunk, gpa, 0);

    const handler_ip: u32 = @intCast(chunk.code.items.len);
    patchU16At(&chunk, handler_operand, handler_ip);

    // Handler body: swap local 0 to `succeed`, then retry the call above.
    try emitOp(&chunk, gpa, .pop); // discard the caught exception
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, succeed_idx);
    try emitOp(&chunk, gpa, .set_local);
    try emitU16(&chunk, gpa, 0);
    try emitOp(&chunk, gpa, .retry_op);

    const after_ip: u16 = @intCast(chunk.code.items.len);
    patchU16At(&chunk, after_operand, after_ip);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 99), result.integer);
    try testing.expectEqual(@as(usize, 0), vm.handlers.items.len);
}

//------------------------------------------------------------------------------
// get_ivar / set_ivar (issue #11)
//------------------------------------------------------------------------------

test "get_ivar: an unset ivar reads as nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const name_idx = try chunk.constants.addSymbol(gpa, "@count");
    try emitU32(&chunk, gpa, name_idx); // operand for the direct-drive execGetIvar call below

    var class_obj = value.Class{ .name = "Widget" };
    var obj = value.Object{ .class = &class_obj };

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .object = &obj });
    try vm.execGetIvar();

    try testing.expect((try vm.stack.pop()) == .nil);
}

test "set_ivar then get_ivar: round-trips a value through the same object" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const name_idx = try chunk.constants.addSymbol(gpa, "@count");
    try emitU32(&chunk, gpa, name_idx); // the pool-index operand both direct-drive calls below read

    var class_obj = value.Class{ .name = "Widget" };
    var obj = value.Object{ .class = &class_obj };
    // `set_ivar` grows its ivars on the VM's heap.

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .object = &obj });

    try vm.stack.push(vm.allocator, .{ .integer = 42 });
    try vm.execSetIvar();

    vm.ip = 0; // rewind: execSetIvar advanced past the same u16 operand
    try vm.execGetIvar();
    try testing.expectEqual(@as(i64, 42), (try vm.stack.pop()).integer);
    try testing.expectEqual(@as(i64, 42), obj.ivars.get("@count").?.integer);
}

test "set_ivar: with a non-object/class self reports TypeMismatch" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const name_idx = try chunk.constants.addSymbol(gpa, "@count");
    try emitU32(&chunk, gpa, name_idx);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(vm.allocator, null, null, .{ .nil = {} });
    try vm.stack.push(vm.allocator, .{ .integer = 1 });

    try testing.expectError(error.TypeMismatch, vm.execSetIvar());
}

//------------------------------------------------------------------------------
// call_method: "new" and "instance_variable_get" builtins (issue #11)
//------------------------------------------------------------------------------

test "call_method: \"new\" on a class allocates a tracked, empty instance of that class" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_obj = value.Class{ .name = "Widget" };
    const class_idx = try addConstantValue(&chunk, gpa, .{ .class = &class_obj });
    const name_idx = try chunk.constants.addSymbol(gpa, "new");

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, class_idx);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0); // argc

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expect(result == .object);
    try testing.expectEqual(&class_obj, result.object.class);
}

test "call_method: \"new\" with arguments on a class without initialize raises ArgumentError" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_obj = value.Class{ .name = "Widget" };
    const class_idx = try addConstantValue(&chunk, gpa, .{ .class = &class_obj });
    const name_idx = try chunk.constants.addSymbol(gpa, "new");
    const one = try chunk.constants.addInteger(gpa, 1);

    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, class_idx);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, one);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 1); // argc

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try expectUncaught(&vm, "ArgumentError", "wrong number of arguments (given 1, expected 0)");
}

test "call_method: \"instance_variable_get\" reads an ivar by symbol, nil if unset" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_obj = value.Class{ .name = "Widget" };
    var obj = value.Object{ .class = &class_obj };
    obj.ivars.put(gpa, "@count", .{ .integer = 7 }) catch unreachable;
    defer obj.deinit(gpa);
    const obj_idx = try addConstantValue(&chunk, gpa, .{ .object = &obj });
    const count_sym = try chunk.constants.addSymbol(gpa, "@count");
    const missing_sym = try chunk.constants.addSymbol(gpa, "@missing");
    const name_idx = try chunk.constants.addSymbol(gpa, "instance_variable_get");

    // obj.instance_variable_get(:@count)
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, obj_idx);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, count_sym);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 1);
    try emitOp(&chunk, gpa, .pop);

    // obj.instance_variable_get(:@missing)
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, obj_idx);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, missing_sym);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 1);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expect(result == .nil); // :@missing
}

//------------------------------------------------------------------------------
// Counter integration test (issue #11's acceptance criteria)
//------------------------------------------------------------------------------

test "acceptance: Counter class -- new/initialize, two increments, instance_variable_get, puts -- prints 2" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const zero = try chunk.constants.addInteger(gpa, 0);
    const one = try chunk.constants.addInteger(gpa, 1);
    const count_ivar = try chunk.constants.addSymbol(gpa, "@count");

    // def initialize
    //   @count = 0
    // end
    const initialize_idx = try emitFunction(&chunk, gpa, "initialize", &.{}, &.{
        .{ .op = .push_const, .u16_operand = zero },
        .{ .op = .dup },
        .{ .op = .set_ivar, .u16_operand = count_ivar },
        .{ .op = .return_op },
    });

    // def increment
    //   @count += 1
    // end
    const increment_idx = try emitFunction(&chunk, gpa, "increment", &.{}, &.{
        .{ .op = .get_ivar, .u16_operand = count_ivar },
        .{ .op = .push_const, .u16_operand = one },
        .{ .op = .add },
        .{ .op = .dup },
        .{ .op = .set_ivar, .u16_operand = count_ivar },
        .{ .op = .return_op },
    });

    var counter_class = value.Class{ .name = "Counter" };
    defer counter_class.methods.deinit(gpa); // methods are chunk-owned constants (see [[borrowed-function]] note elsewhere in this file)
    try counter_class.methods.put(gpa, "initialize", chunk.constants.get(initialize_idx).function);
    try counter_class.methods.put(gpa, "increment", chunk.constants.get(increment_idx).function);
    const class_idx = try addConstantValue(&chunk, gpa, .{ .class = &counter_class });

    const new_sym = try chunk.constants.addSymbol(gpa, "new");
    const increment_sym = try chunk.constants.addSymbol(gpa, "increment");
    const ivar_get_sym = try chunk.constants.addSymbol(gpa, "instance_variable_get");
    const puts_sym = try chunk.constants.addSymbol(gpa, "puts");

    // c = Counter.new  (`new` runs initialize itself and evaluates to the
    // instance — see execCallMethod's "new" comment)
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, class_idx);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, new_sym);
    try emitByte(&chunk, gpa, 0);
    try emitOp(&chunk, gpa, .set_local);
    try emitU16(&chunk, gpa, 0); // local 0 = c

    // c.increment; c.increment
    for (0..2) |_| {
        try emitOp(&chunk, gpa, .push_local);
        try emitU16(&chunk, gpa, 0);
        try emitOp(&chunk, gpa, .call_method);
        try emitU32(&chunk, gpa, increment_sym);
        try emitByte(&chunk, gpa, 0);
        try emitOp(&chunk, gpa, .pop);
    }

    // puts c.instance_variable_get(:@count)
    try emitOp(&chunk, gpa, .push_self);
    try emitOp(&chunk, gpa, .push_local);
    try emitU16(&chunk, gpa, 0);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, count_ivar);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, ivar_get_sym);
    try emitByte(&chunk, gpa, 1);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, puts_sym);
    try emitByte(&chunk, gpa, 1);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var vm = try VM.init(gpa, &chunk, &out.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expect(result == .nil); // puts's return value
    try testing.expectEqualStrings("2\n", out.written());
}

test "acceptance: Counter class semantics match the tree-walker's ivar result" {
    const gpa = testing.allocator;

    // Same program as the VM integration test above, run through
    // `eval.zig` instead (whose tree-walker already supports class_def,
    // `new`, and ivars — see eval.zig's "Point.new" tests) — the compiler
    // doesn't lower classes/ivars yet (see compiler.zig's `compileDef`/
    // `compileCall` doc comments), so this can't go through the shared
    // source-text pipeline `vm_e2e_test.zig` uses; comparing the two
    // engines' *semantics* on an equivalent hand-built program is this
    // slice's stand-in for that until compiler support lands.
    const ast_mod = @import("ast");
    const eval_mod = @import("eval.zig");
    const env_mod = @import("env.zig");

    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = ast_mod.AstArena.init(arena_impl.allocator());

    const init_body = ast_mod.makeInstanceVarWrite(arena, "@count", ast_mod.makeInteger(arena, 0));
    const init_def = ast_mod.makeDef(arena, "initialize", &.{}, init_body);

    const inc_body = ast_mod.makeInstanceVarWrite(
        arena,
        "@count",
        ast_mod.makeBinary(arena, .add, ast_mod.makeInstanceVarRead(arena, "@count"), ast_mod.makeInteger(arena, 1)),
    );
    const inc_def = ast_mod.makeDef(arena, "increment", &.{}, inc_body);

    const class_body = arena.alloc(ast_mod.Node, 2);
    class_body[0] = init_def;
    class_body[1] = inc_def;

    var env = env_mod.Environment.init(gpa, null);
    defer env.deinit();
    var discard: std.Io.Writer.Discarding = .init(&.{});

    _ = try eval_mod.eval(ast_mod.makeClassDef(arena, "Counter", null, ast_mod.makeStatements(arena, class_body)), &env, gpa, &discard.writer);

    const new_call = ast_mod.makeCall(arena, ast_mod.makeConstantRead(arena, "Counter"), "new", &.{}, null);
    const c = try eval_mod.eval(new_call, &env, gpa, &discard.writer);
    try env.set("c", c);

    const increment_call = ast_mod.makeCall(arena, ast_mod.makeLocalVarRead(arena, "c"), "increment", &.{}, null);
    _ = try eval_mod.eval(increment_call, &env, gpa, &discard.writer);
    _ = try eval_mod.eval(increment_call, &env, gpa, &discard.writer);

    try testing.expectEqual(@as(i64, 2), c.object.ivars.get("@count").?.integer);
    // Matches the VM's hand-built Counter test above exactly: both engines
    // agree the final `@count` is 2.
}

//------------------------------------------------------------------------------
// Exception handling through method dispatch (issue #11)
//------------------------------------------------------------------------------

test "acceptance: an exception raised inside a call_method-dispatched method unwinds to an outer rescue" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var class_obj = value.Class{ .name = "Boom" };
    defer class_obj.methods.deinit(gpa);
    var error_class = value.Class{ .name = "BoomError" };
    const error_class_idx = try addConstantValue(&chunk, gpa, .{ .class = &error_class });
    var error_obj = value.Object{ .class = &error_class };
// The VM records where it was raised in its ivars, on its heap.
    const error_obj_idx = try addConstantValue(&chunk, gpa, .{ .object = &error_obj });
    const answer = try chunk.constants.addInteger(gpa, 99);

    // def explode
    //   raise BoomError.new  -- stands in for `raise BoomError.new`; here
    //   just raises a pre-built instance, since constructor args aren't
    //   this test's concern
    // end
    const explode_idx = try emitFunction(&chunk, gpa, "explode", &.{}, &.{
        .{ .op = .push_const, .u16_operand = error_obj_idx },
        .{ .op = .raise },
    });
    try class_obj.methods.put(gpa, "explode", chunk.constants.get(explode_idx).function);

    var obj = value.Object{ .class = &class_obj };

// The VM records where it was raised in its ivars, on its heap.
    const obj_idx = try addConstantValue(&chunk, gpa, .{ .object = &obj });
    const explode_sym = try chunk.constants.addSymbol(gpa, "explode");

    try emitOp(&chunk, gpa, .push_handler);
    try emitU32(&chunk, gpa, error_class_idx);
    const handler_operand = chunk.code.items.len;
    try emitU32(&chunk, gpa, 0);

    // Protected region: dispatches through call_method (not a bare `call`)
    // into a user-defined method that raises — proving the handler stack
    // correctly unwinds across a `call_method`-opened frame too.
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, obj_idx);
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, explode_sym);
    try emitByte(&chunk, gpa, 0);

    const handler_ip: u32 = @intCast(chunk.code.items.len);
    patchU16At(&chunk, handler_operand, handler_ip);

    try emitOp(&chunk, gpa, .pop); // discard the caught exception
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, answer);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 99), result.integer);
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
    try testing.expectEqual(@as(usize, 0), vm.handlers.items.len);
}

test "acceptance: \"def add(a, b)\\n a + b\\nend\\nputs add(3, 4)\" compiles and runs, printing 7" {
    const gpa = testing.allocator;
    const prism = @import("../compiler/prism.zig");
    const translator = @import("../compiler/translator.zig");
    const source = "def add(a, b)\n  a + b\nend\nputs add(3, 4)\n";

    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const fola_node = translator.translate(&trans, root);
    try testing.expect(!trans.hasErrors());

    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(fola_node);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();

    const result = try machine.run();
    try testing.expect(result == .nil); // `puts`'s return value, matching Ruby
    try testing.expectEqualStrings("7\n", out.written());
}

//------------------------------------------------------------------------------
// Inline caches for call_method dispatch (issue #12)
//------------------------------------------------------------------------------

test "execCallMethod: a fresh call site's cache starts uninitialized" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const greet_idx = try emitFunction(&chunk, gpa, "greet", &.{}, &.{
        .{ .op = .push_self },
        .{ .op = .return_op },
    });

    var class_obj = value.Class{ .name = "Widget" };
    defer class_obj.methods.deinit(gpa);
    try class_obj.methods.put(gpa, "greet", chunk.constants.get(greet_idx).function);

    var obj = value.Object{ .class = &class_obj };
    defer obj.deinit(gpa);

    const name_idx = try chunk.constants.addSymbol(gpa, "greet");
    const call_site = chunk.code.items.len + 1; // past the call_method opcode byte
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0); // argc

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectEqual(@as(usize, 0), vm.inline_caches.count());

    try vm.frames.append(vm.allocator, .{ .bp = 0 });
    try vm.stack.push(vm.allocator, .{ .object = &obj });
    vm.ip = call_site;
    try vm.execCallMethod(false);

    const cache = vm.inline_caches.get(call_site).?;
    try testing.expectEqual(inline_cache_mod.State.monomorphic, cache.state());
    try testing.expectEqual(@as(usize, 1), cache.misses);
    try testing.expectEqual(@as(usize, 0), cache.hits);
}

test "execCallMethod: repeated calls at the same call site hit the inline cache after the first miss" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const greet_idx = try emitFunction(&chunk, gpa, "greet", &.{}, &.{
        .{ .op = .push_self },
        .{ .op = .return_op },
    });

    var class_obj = value.Class{ .name = "Widget" };
    defer class_obj.methods.deinit(gpa);
    try class_obj.methods.put(gpa, "greet", chunk.constants.get(greet_idx).function);

    var obj = value.Object{ .class = &class_obj };
    defer obj.deinit(gpa);

    const name_idx = try chunk.constants.addSymbol(gpa, "greet");
    const call_site = chunk.code.items.len + 1;
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0); // argc

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    // Mirrors the implicit top-level frame `run()` pushes before executing
    // any bytecode — needed since we're calling `execCallMethod` directly
    // rather than through `run()`'s dispatch loop, to hammer one call site
    // repeatedly without building a real bytecode loop.
    try vm.frames.append(vm.allocator, .{ .bp = 0 });

    const repeats = 5;
    var i: usize = 0;
    while (i < repeats) : (i += 1) {
        try vm.stack.push(vm.allocator, .{ .object = &obj });
        vm.ip = call_site;
        try vm.execCallMethod(false);
    }

    const cache = vm.inline_caches.get(call_site).?;
    try testing.expectEqual(inline_cache_mod.State.monomorphic, cache.state());
    try testing.expectEqual(@as(usize, 1), cache.misses);
    try testing.expectEqual(@as(usize, repeats - 1), cache.hits);
}

test "execCallMethod: distinct classes at the same call site make its cache polymorphic, then megamorphic" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const greet_idx = try emitFunction(&chunk, gpa, "greet", &.{}, &.{
        .{ .op = .push_self },
        .{ .op = .return_op },
    });
    const func = chunk.constants.get(greet_idx).function;

    const class_count = inline_cache_mod.max_entries + 2;
    var classes: [class_count]value.Class = undefined;
    for (&classes) |*c| {
        c.* = .{ .name = "Widget" };
        try c.methods.put(gpa, "greet", func);
    }
    defer for (&classes) |*c| c.methods.deinit(gpa);

    var objs: [class_count]value.Object = undefined;
    for (&objs, 0..) |*o, idx| o.* = .{ .class = &classes[idx] };
    defer for (&objs) |*o| o.deinit(gpa);

    const name_idx = try chunk.constants.addSymbol(gpa, "greet");
    const call_site = chunk.code.items.len + 1;
    try emitOp(&chunk, gpa, .call_method);
    try emitU32(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0); // argc

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();
    try vm.frames.append(vm.allocator, .{ .bp = 0 });

    for (&objs) |*o| {
        try vm.stack.push(vm.allocator, .{ .object = o });
        vm.ip = call_site;
        try vm.execCallMethod(false);
    }

    const cache = vm.inline_caches.get(call_site).?;
    try testing.expectEqual(inline_cache_mod.State.megamorphic, cache.state());
}

/// Monotonic nanosecond timestamp for the benchmark below. `std.time` in
/// this Zig version no longer exposes a `Timer`/`Instant` (moved behind
/// the new async `Io` interface), so this reaches straight for libc's
/// `clock_gettime` instead — simplest thing that works without pulling in
/// an `Io` implementation just to time a loop.
fn nowNs() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

// Benchmark: prints how much faster a cache hit resolves a method than a
// full `findInstanceMethod` walk, on a superclass chain deep enough that
// the walk isn't free. Not a correctness test on its own (see the
// `execCallMethod` tests above for that) — this is the "with/without
// caching" measurement the inline-cache task asked for; it prints its
// numbers rather than asserting a hard speedup ratio, since wall-clock
// timing under `zig build test` is too noisy (shared CI runners, thermal
// throttling, etc.) to make a strict threshold reliable.
test "benchmark: inline cache hit vs. full method resolution on a deep superclass chain" {
    const gpa = testing.allocator;

    const depth = 8;
    var classes: [depth]value.Class = undefined;
    for (&classes, 0..) |*c, i| {
        c.* = .{ .name = "C", .superclass = if (i == 0) null else &classes[i - 1] };
    }
    defer classes[0].methods.deinit(gpa);

    var func = value.UserFunction{ .name = "value", .params = &.{}, .body = undefined };
    try classes[0].methods.put(gpa, "value", &func);
    const leaf = &classes[depth - 1];

    const iterations = 200_000;

    const start_uncached = nowNs();
    var i: usize = 0;
    var uncached_found: ?*value.UserFunction = null;
    while (i < iterations) : (i += 1) {
        uncached_found = VM.findInstanceMethod(leaf, "value");
        std.mem.doNotOptimizeAway(uncached_found);
    }
    const uncached_ns = nowNs() - start_uncached;

    var cache: inline_cache_mod.InlineCache = .{};
    cache.insert(leaf, &func);

    const start_cached = nowNs();
    i = 0;
    var cached_found: ?*value.UserFunction = null;
    while (i < iterations) : (i += 1) {
        cached_found = cache.lookup(leaf);
        std.mem.doNotOptimizeAway(cached_found);
    }
    const cached_ns = nowNs() - start_cached;

    // Printed only in optimized builds (`zig build bench
    // -Doptimize=ReleaseFast` also runs this test): Debug timings aren't
    // meaningful, and anything a passing test writes to stderr makes `zig
    // build test` show the step under a misleading "failed command" heading.
    if (@import("builtin").mode != .Debug) std.debug.print(
        "\n[inline cache benchmark] {d} iterations, superclass depth {d}: " ++
            "uncached={d}ns ({d:.1}ns/call) cached={d}ns ({d:.1}ns/call), {d:.2}x faster\n",
        .{
            iterations,
            depth,
            uncached_ns,
            @as(f64, @floatFromInt(uncached_ns)) / iterations,
            cached_ns,
            @as(f64, @floatFromInt(cached_ns)) / iterations,
            @as(f64, @floatFromInt(uncached_ns)) / @as(f64, @floatFromInt(@max(cached_ns, 1))),
        },
    );

    // Both paths must still agree on the answer — a "faster but wrong"
    // cache would defeat the point.
    try testing.expectEqual(@as(?*value.UserFunction, &func), uncached_found);
    try testing.expectEqual(@as(?*value.UserFunction, &func), cached_found);
}

test "lshift past 64 bits promotes to a big integer; rshift saturates" {
    var arena_impl = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_impl.deinit();
    const gpa = arena_impl.allocator();
    var chunk: Chunk = .{};

    const one = try chunk.constants.addInteger(gpa, 1);
    const seventy = try chunk.constants.addInteger(gpa, 70);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, one);
    try emitOp(&chunk, gpa, .push_const);
    try emitU32(&chunk, gpa, seventy);
    try emitOp(&chunk, gpa, .lshift);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = try VM.init(gpa, &chunk, &discard.writer);
    const result = try vm.run();
    try testing.expectEqualStrings("1180591620717411303424", try result.big_integer.managed.toString(gpa, 10, .lower));

    var chunk2: Chunk = .{};
    const minus = try chunk2.constants.addInteger(gpa, -5);
    const big_count = try chunk2.constants.addInteger(gpa, 100);
    try emitOp(&chunk2, gpa, .push_const);
    try emitU32(&chunk2, gpa, minus);
    try emitOp(&chunk2, gpa, .push_const);
    try emitU32(&chunk2, gpa, big_count);
    try emitOp(&chunk2, gpa, .rshift);
    var vm2 = try VM.init(gpa, &chunk2, &discard.writer);
    try testing.expectEqual(@as(i64, -1), (try vm2.run()).integer);
}
