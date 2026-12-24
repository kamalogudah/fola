//! Program-wide static source loader for ahead-of-time (AOT) compilation.
//!
//! Starting from an entry Fola file, discovers statically resolvable
//! `require` and `require_relative` dependencies using Fola's loading rules
//! (`src/vm/loading.zig`, `src/vm/eval.zig`, `src/vm/vm.zig`):
//!
//! - `require_relative "feature"` resolves relative to the calling file's
//!   directory, trying the exact name when it already has a `.fola`/`.rb`
//!   extension, else `.fola` then `.rb`.
//! - `require "feature"` resolves absolute, `.`/`..`/`./`/`../`, and `~`
//!   paths directly, and bare feature names across `lib_paths` (`-I` and
//!   `$FOLALIB`), trying `.fola` then `.rb` in order.
//! - Each loaded file is deduplicated by canonical `realPath`, preserving
//!   exact source identity (`display_path` + `real_path`) and pre-order DFS
//!   load order.
//! - Dependency cycles are detected on the active load stack and recorded on
//!   their edges consistently with Fola's `$LOADED_FEATURES` semantics (a
//!   file is marked loaded before its body runs, so a circular `require`
//!   does not recurse infinitely).
//! - Unresolved dependencies, unsupported builtin libraries, native
//!   extensions, and dynamic loading (`require` / `require_relative` with
//!   non-literal arguments, `load`, `autoload`, `Kernel.require`, ...) are
//!   rejected with source-located diagnostics before Zig is invoked.

const std = @import("std");
const ast = @import("ast");
const loader = @import("loader.zig");
const env_mod = @import("../vm/env.zig");
const loading = @import("../vm/loading.zig");
const file = @import("../vm/file.zig");
const extension = @import("../vm/extension.zig");

/// Index of a unique source file in `CompilationUnit.sources`.
/// Index `0` is always the entry file.
pub const SourceId = usize;

/// Supported static require-style dependency forms.
pub const LoadKind = enum {
    require,
    require_relative,
};

/// A single static `require` or `require_relative` call site.
pub const DependencyEdge = struct {
    /// Source file containing the call site.
    from: SourceId,
    /// Resolved target source file.
    to: SourceId,
    /// The AST call node at this site.
    call: *ast.CallNode,
    /// Whether this call is `require` or `require_relative`.
    kind: LoadKind,
    /// Literal feature string written in source.
    feature: []const u8,
    /// Source location of the call in `from`.
    loc: ast.Location,
    /// True when `to` was already on the active loading stack (dependency cycle).
    is_cycle: bool,
    /// True when `to` had already been discovered before this call site.
    is_duplicate: bool,
};

/// One unique parsed source file inside a `CompilationUnit`.
pub const SourceFile = struct {
    id: SourceId,
    /// Path used for diagnostics and `require_relative` directory resolution.
    display_path: []const u8,
    /// Canonical `File.realpath` used for deduplication and cycle detection.
    real_path: []const u8,
    /// Parsed AST and owned source/Prism/AST arenas.
    parsed: env_mod.ParsedSource,
    /// Whether this source is the compilation unit's entry file (`id == 0`).
    is_entry: bool,
    /// Indices into `CompilationUnit.edges` for static require sites in this
    /// file, in AST traversal order.
    outgoing_edges: []const usize = &.{},
};

/// Category of a pre-codegen AOT loading diagnostic.
pub const DiagnosticKind = enum {
    read_error,
    syntax_error,
    unresolved_dependency,
    unsupported_builtin_feature,
    unsupported_native_extension,
    unsupported_dynamic_load,
    invalid_program_root,
};

/// Source-located failure reported before invoking Zig.
pub const Diagnostic = struct {
    kind: DiagnosticKind,
    path: []const u8,
    line: u32,
    column: u32,
    message: []const u8,

    pub fn deinit(self: *Diagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.message);
    }

    /// Format this diagnostic to `writer` in Fola's standard diagnostic style.
    pub fn write(self: *const Diagnostic, writer: *std.Io.Writer) !void {
        if (self.kind == .syntax_error) {
            try writer.print("{s}\n", .{self.message});
        } else {
            try writer.print("{s}:{d}: AOT: {s}\n", .{ self.path, self.line, self.message });
        }
    }
};

/// Configuration for program-wide static dependency discovery.
pub const LoadOptions = struct {
    io: std.Io,
    /// Search directories for `require` (`-I` and `$FOLALIB`).
    lib_paths: []const []const u8 = &.{},
    /// `$HOME`, used when expanding leading `~` paths.
    home_dir: ?[]const u8 = null,
    /// Optional already-read source text for the entry file.
    entry_source: ?[]const u8 = null,
};

/// The loaded, validated multi-file program unit handed to AOT analysis and
/// Zig code generation.
pub const CompilationUnit = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    /// All unique source files in deterministic load order. `sources[0]` is
    /// the entry file; dependencies appear in the order first discovered.
    sources: std.ArrayList(SourceFile) = .empty,
    /// Every static `require` / `require_relative` edge across the unit.
    edges: std.ArrayList(DependencyEdge) = .empty,
    /// O(1) lookup from `@intFromPtr(call_node)` to its index in `edges`.
    call_edges: std.AutoHashMap(usize, usize),
    /// Canonical `real_path` -> `SourceId` deduplication map.
    by_real_path: std.StringHashMap(SourceId),
    /// True if at least one dependency cycle was encountered.
    has_cycles: bool = false,
    /// True if any file statically required the entry file itself.
    entry_required: bool = false,

    pub fn init(allocator: std.mem.Allocator) CompilationUnit {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .call_edges = std.AutoHashMap(usize, usize).init(allocator),
            .by_real_path = std.StringHashMap(SourceId).init(allocator),
        };
    }

    pub fn deinit(self: *CompilationUnit) void {
        for (self.sources.items) |src| {
            src.parsed.release(src.parsed.context);
        }
        self.sources.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.call_edges.deinit();
        self.by_real_path.deinit();
        self.arena.deinit();
    }

    /// The entry source file (`sources[0]`).
    pub fn entry(self: *const CompilationUnit) *const SourceFile {
        return &self.sources.items[0];
    }

    /// Look up the resolved dependency edge for a static `require` or
    /// `require_relative` AST call node, or `null` for any other call.
    pub fn edgeForCall(self: *const CompilationUnit, call: *const ast.CallNode) ?DependencyEdge {
        const idx = self.call_edges.get(@intFromPtr(call)) orelse return null;
        return self.edges.items[idx];
    }

    /// Look up a loaded source file by its canonical real path.
    pub fn sourceByRealPath(self: *const CompilationUnit, real_path: []const u8) ?SourceId {
        return self.by_real_path.get(real_path);
    }
};

/// Result of loading a program into an AOT `CompilationUnit`.
pub const LoadResult = union(enum) {
    ok: CompilationUnit,
    err: Diagnostic,

    pub fn deinit(self: *LoadResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*unit| unit.deinit(),
            .err => |*diag| diag.deinit(allocator),
        }
    }
};

/// Load `entry_path` and all of its statically resolvable `require` /
/// `require_relative` dependencies into a single `CompilationUnit`.
pub fn load(allocator: std.mem.Allocator, entry_path: []const u8, options: LoadOptions) error{OutOfMemory}!LoadResult {
    var state = LoaderState{
        .allocator = allocator,
        .scratch = std.heap.ArenaAllocator.init(allocator),
        .options = options,
        .unit = CompilationUnit.init(allocator),
    };
    errdefer state.unit.deinit();
    defer state.scratch.deinit();
    defer state.active_stack.deinit(allocator);

    const entry_id = (try state.loadFile(entry_path, options.entry_source, true)) orelse {
        const diag = state.diagnostic.?;
        state.unit.deinit();
        return .{ .err = diag };
    };
    std.debug.assert(entry_id == 0);

    return .{ .ok = state.unit };
}

const ResolveResult = union(enum) {
    found: struct {
        display_path: []const u8,
        real_path: []const u8,
    },
    failed,
};

const LoaderState = struct {
    allocator: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    options: LoadOptions,
    unit: CompilationUnit,
    active_stack: std.ArrayList(SourceId) = .empty,
    diagnostic: ?Diagnostic = null,

    fn setDiagnostic(
        self: *LoaderState,
        kind: DiagnosticKind,
        path: []const u8,
        loc: ast.Location,
        comptime fmt: []const u8,
        args: anytype,
    ) error{OutOfMemory}!void {
        if (self.diagnostic != null) return;
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const owned_message = try std.fmt.allocPrint(self.allocator, fmt, args);
        self.diagnostic = .{
            .kind = kind,
            .path = owned_path,
            .line = if (loc.line == 0) 1 else loc.line,
            .column = loc.column,
            .message = owned_message,
        };
    }

    fn setSyntaxDiagnostic(self: *LoaderState, path: []const u8, message: []const u8) error{OutOfMemory}!void {
        if (self.diagnostic != null) return;
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const owned_message = try self.allocator.dupe(u8, message);
        self.diagnostic = .{
            .kind = .syntax_error,
            .path = owned_path,
            .line = extractLineFromSyntaxMessage(path, message),
            .column = 0,
            .message = owned_message,
        };
    }

    fn isActive(self: *const LoaderState, id: SourceId) bool {
        for (self.active_stack.items) |active| {
            if (active == id) return true;
        }
        return false;
    }

    fn loadFile(self: *LoaderState, path: []const u8, preloaded_source: ?[]const u8, is_entry: bool) error{OutOfMemory}!?SourceId {
        const owned_source: ?[]u8 = if (preloaded_source == null) blk: {
            const data = file.readFile(self.options.io, self.allocator, path) catch |err| {
                try self.setDiagnostic(.read_error, path, .none(), "cannot read '{s}': {s}", .{ path, @errorName(err) });
                return null;
            };
            break :blk data;
        } else null;
        defer if (owned_source) |buf| self.allocator.free(buf);
        const source = preloaded_source orelse owned_source.?;

        const arena = self.unit.arena.allocator();
        const scratch = self.scratch.allocator();
        const display_path = try arena.dupe(u8, path);
        const real_path = blk: {
            const resolved = file.realPath(self.options.io, scratch, path) catch {
                // Fall back to lexical expansion only when entry_source was
                // provided in memory without a backing file on disk.
                if (is_entry and preloaded_source != null) {
                    const cwd = file.currentPath(self.options.io, scratch) catch break :blk try arena.dupe(u8, path);
                    const expanded = file.expandPath(scratch, path, null, cwd, self.options.home_dir) catch break :blk try arena.dupe(u8, path);
                    break :blk try arena.dupe(u8, expanded);
                }
                try self.setDiagnostic(.read_error, path, .none(), "cannot resolve real path for '{s}'", .{path});
                return null;
            };
            break :blk try arena.dupe(u8, resolved);
        };

        const parsed_result = try loader.parseSource(self.allocator, display_path, source);
        const parsed = switch (parsed_result) {
            .syntax_error => |msg| {
                defer self.allocator.free(msg);
                try self.setSyntaxDiagnostic(display_path, msg);
                return null;
            },
            .parsed => |p| p,
        };
        var keep_parsed = false;
        defer if (!keep_parsed) parsed.release(parsed.context);

        if (parsed.root != .program) {
            try self.setDiagnostic(.invalid_program_root, display_path, .none(), "unsupported program root", .{});
            return null;
        }

        const id: SourceId = self.unit.sources.items.len;
        try self.unit.sources.append(self.allocator, .{
            .id = id,
            .display_path = display_path,
            .real_path = real_path,
            .parsed = parsed,
            .is_entry = is_entry,
        });
        keep_parsed = true;
        try self.unit.by_real_path.put(real_path, id);

        try self.active_stack.append(self.allocator, id);
        defer _ = self.active_stack.pop();

        var outgoing: std.ArrayList(usize) = .empty;
        defer outgoing.deinit(self.allocator);

        const load_shadowed = scopeDefinesMethod(parsed.root, "load");
        if (!try self.scanNode(id, parsed.root, load_shadowed, &outgoing)) return null;

        self.unit.sources.items[id].outgoing_edges = try arena.dupe(usize, outgoing.items);
        return id;
    }

    fn scanNode(
        self: *LoaderState,
        source_id: SourceId,
        node: ast.Node,
        load_shadowed: bool,
        outgoing: *std.ArrayList(usize),
    ) error{OutOfMemory}!bool {
        switch (node) {
            .program => |n| {
                for (n.statements) |stmt| {
                    if (!try self.scanNode(source_id, stmt, load_shadowed, outgoing)) return false;
                }
            },
            .statements => |n| {
                for (n.statements) |stmt| {
                    if (!try self.scanNode(source_id, stmt, load_shadowed, outgoing)) return false;
                }
            },
            .integer_literal,
            .float_literal,
            .string_literal,
            .symbol_literal,
            .true_literal,
            .false_literal,
            .nil_literal,
            .local_variable_read,
            .instance_variable_read,
            .class_variable_read,
            .global_variable_read,
            .constant_read,
            .alias,
            .self,
            .redo_node,
            .retry,
            .no_op,
            => {},
            .array_literal => |n| {
                for (n.elements) |elem| {
                    if (!try self.scanNode(source_id, elem, load_shadowed, outgoing)) return false;
                }
            },
            .hash_literal => |n| {
                for (n.elements) |pair| {
                    if (!try self.scanNode(source_id, pair.key, load_shadowed, outgoing)) return false;
                    if (!try self.scanNode(source_id, pair.value, load_shadowed, outgoing)) return false;
                }
            },
            .local_variable_write => |n| {
                if (!try self.scanNode(source_id, n.value, load_shadowed, outgoing)) return false;
            },
            .instance_variable_write => |n| {
                if (!try self.scanNode(source_id, n.value, load_shadowed, outgoing)) return false;
            },
            .class_variable_write => |n| {
                if (!try self.scanNode(source_id, n.value, load_shadowed, outgoing)) return false;
            },
            .global_variable_write => |n| {
                if (!try self.scanNode(source_id, n.value, load_shadowed, outgoing)) return false;
            },
            .constant_write => |n| {
                if (!try self.scanNode(source_id, n.value, load_shadowed, outgoing)) return false;
            },
            .constant_path_write => |n| {
                if (n.parent) |p| {
                    if (!try self.scanNode(source_id, p, load_shadowed, outgoing)) return false;
                }
                if (!try self.scanNode(source_id, n.value, load_shadowed, outgoing)) return false;
            },
            .binary => |n| {
                if (!try self.scanNode(source_id, n.left, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.right, load_shadowed, outgoing)) return false;
            },
            .unary => |n| {
                if (!try self.scanNode(source_id, n.operand, load_shadowed, outgoing)) return false;
            },
            .index => |n| {
                if (!try self.scanNode(source_id, n.object, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.index, load_shadowed, outgoing)) return false;
            },
            .range => |n| {
                if (!try self.scanNode(source_id, n.start, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.end, load_shadowed, outgoing)) return false;
            },
            .splat => |n| {
                if (!try self.scanNode(source_id, n.value, load_shadowed, outgoing)) return false;
            },
            .def => |n| {
                if (n.receiver) |r| {
                    if (!try self.scanNode(source_id, r, load_shadowed, outgoing)) return false;
                }
                for (n.params) |param| {
                    if (param.default_value) |d| {
                        if (!try self.scanNode(source_id, d, load_shadowed, outgoing)) return false;
                    }
                }
                if (!try self.scanNode(source_id, n.body, load_shadowed, outgoing)) return false;
            },
            .class_def => |n| {
                if (n.superclass) |s| {
                    if (!try self.scanNode(source_id, s, load_shadowed, outgoing)) return false;
                }
                const class_shadows_load = load_shadowed or scopeDefinesMethod(n.body, "load");
                if (!try self.scanNode(source_id, n.body, class_shadows_load, outgoing)) return false;
            },
            .module_def => |n| {
                const mod_shadows_load = load_shadowed or scopeDefinesMethod(n.body, "load");
                if (!try self.scanNode(source_id, n.body, mod_shadows_load, outgoing)) return false;
            },
            .call => |n| {
                if (!try self.scanCall(source_id, n, load_shadowed, outgoing)) return false;
            },
            .block => |n| {
                for (n.params) |param| {
                    if (param.default_value) |d| {
                        if (!try self.scanNode(source_id, d, load_shadowed, outgoing)) return false;
                    }
                }
                if (!try self.scanNode(source_id, n.body, load_shadowed, outgoing)) return false;
            },
            .return_node => |n| {
                if (n.value) |v| {
                    if (!try self.scanNode(source_id, v, load_shadowed, outgoing)) return false;
                }
            },
            .yield_node => |n| {
                for (n.args) |arg| {
                    if (!try self.scanNode(source_id, arg, load_shadowed, outgoing)) return false;
                }
            },
            .super_node => |n| {
                for (n.args) |arg| {
                    if (!try self.scanNode(source_id, arg, load_shadowed, outgoing)) return false;
                }
                if (n.block) |b| {
                    if (!try self.scanNode(source_id, b, load_shadowed, outgoing)) return false;
                }
            },
            .if_node => |n| {
                if (!try self.scanNode(source_id, n.condition, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.then_branch, load_shadowed, outgoing)) return false;
                for (n.elsif_branches) |branch| {
                    if (!try self.scanNode(source_id, branch.condition, load_shadowed, outgoing)) return false;
                    if (!try self.scanNode(source_id, branch.body, load_shadowed, outgoing)) return false;
                }
                if (n.else_branch) |e| {
                    if (!try self.scanNode(source_id, e, load_shadowed, outgoing)) return false;
                }
            },
            .unless_node => |n| {
                if (!try self.scanNode(source_id, n.condition, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.then_branch, load_shadowed, outgoing)) return false;
                if (n.else_branch) |e| {
                    if (!try self.scanNode(source_id, e, load_shadowed, outgoing)) return false;
                }
            },
            .while_node => |n| {
                if (!try self.scanNode(source_id, n.condition, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.body, load_shadowed, outgoing)) return false;
            },
            .for_node => |n| {
                if (!try self.scanNode(source_id, n.iterable, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.body, load_shadowed, outgoing)) return false;
            },
            .case_node => |n| {
                if (n.expression) |e| {
                    if (!try self.scanNode(source_id, e, load_shadowed, outgoing)) return false;
                }
                for (n.whens) |when| {
                    for (when.conditions) |cond| {
                        if (!try self.scanNode(source_id, cond, load_shadowed, outgoing)) return false;
                    }
                    if (!try self.scanNode(source_id, when.body, load_shadowed, outgoing)) return false;
                }
                if (n.else_branch) |e| {
                    if (!try self.scanNode(source_id, e, load_shadowed, outgoing)) return false;
                }
            },
            .when_node => |n| {
                for (n.conditions) |cond| {
                    if (!try self.scanNode(source_id, cond, load_shadowed, outgoing)) return false;
                }
                if (!try self.scanNode(source_id, n.body, load_shadowed, outgoing)) return false;
            },
            .case_match_node => |n| {
                if (!try self.scanNode(source_id, n.expression, load_shadowed, outgoing)) return false;
                for (n.clauses) |clause| {
                    if (clause.guard) |g| {
                        if (!try self.scanNode(source_id, g, load_shadowed, outgoing)) return false;
                    }
                    if (!try self.scanNode(source_id, clause.body, load_shadowed, outgoing)) return false;
                }
                if (n.else_branch) |e| {
                    if (!try self.scanNode(source_id, e, load_shadowed, outgoing)) return false;
                }
            },
            .and_node => |n| {
                if (!try self.scanNode(source_id, n.left, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.right, load_shadowed, outgoing)) return false;
            },
            .or_node => |n| {
                if (!try self.scanNode(source_id, n.left, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.right, load_shadowed, outgoing)) return false;
            },
            .break_node => |n| {
                if (n.value) |v| {
                    if (!try self.scanNode(source_id, v, load_shadowed, outgoing)) return false;
                }
            },
            .next_node => |n| {
                if (n.value) |v| {
                    if (!try self.scanNode(source_id, v, load_shadowed, outgoing)) return false;
                }
            },
            .begin => |n| {
                if (!try self.scanNode(source_id, n.body, load_shadowed, outgoing)) return false;
                for (n.rescues) |rescue| {
                    for (rescue.exceptions) |exc| {
                        if (!try self.scanNode(source_id, exc, load_shadowed, outgoing)) return false;
                    }
                    if (!try self.scanNode(source_id, rescue.body, load_shadowed, outgoing)) return false;
                }
                if (n.else_branch) |e| {
                    if (!try self.scanNode(source_id, e, load_shadowed, outgoing)) return false;
                }
                if (n.ensure_branch) |ens| {
                    if (!try self.scanNode(source_id, ens.body, load_shadowed, outgoing)) return false;
                }
            },
            .rescue => |n| {
                for (n.exceptions) |exc| {
                    if (!try self.scanNode(source_id, exc, load_shadowed, outgoing)) return false;
                }
                if (!try self.scanNode(source_id, n.body, load_shadowed, outgoing)) return false;
            },
            .ensure => |n| {
                if (!try self.scanNode(source_id, n.body, load_shadowed, outgoing)) return false;
            },
            .assignment => |n| {
                if (!try self.scanNode(source_id, n.target, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.value, load_shadowed, outgoing)) return false;
            },
            .multi_write => |n| {
                for (n.lefts) |t| {
                    if (!try self.scanNode(source_id, t, load_shadowed, outgoing)) return false;
                }
                if (n.rest) |r| {
                    if (!try self.scanNode(source_id, r, load_shadowed, outgoing)) return false;
                }
                for (n.rights) |t| {
                    if (!try self.scanNode(source_id, t, load_shadowed, outgoing)) return false;
                }
                if (n.value) |v| {
                    if (!try self.scanNode(source_id, v, load_shadowed, outgoing)) return false;
                }
            },
            .op_assign => |n| {
                if (!try self.scanNode(source_id, n.target, load_shadowed, outgoing)) return false;
                if (!try self.scanNode(source_id, n.value, load_shadowed, outgoing)) return false;
            },
        }
        return true;
    }

    fn scanCall(
        self: *LoaderState,
        source_id: SourceId,
        call: *ast.CallNode,
        load_shadowed: bool,
        outgoing: *std.ArrayList(usize),
    ) error{OutOfMemory}!bool {
        const caller_path = self.unit.sources.items[source_id].display_path;
        if (!call.constant_path) {
            const is_kernel_receiver = if (call.receiver) |r|
                r == .constant_read and std.mem.eql(u8, r.constant_read.name, "Kernel")
            else
                false;

            if (is_kernel_receiver and (std.mem.eql(u8, call.method, "require") or
                std.mem.eql(u8, call.method, "require_relative") or
                std.mem.eql(u8, call.method, "load") or
                std.mem.eql(u8, call.method, "autoload")))
            {
                try self.setDiagnostic(
                    .unsupported_dynamic_load,
                    caller_path,
                    call.loc,
                    "dynamic loading via 'Kernel.{s}' is not supported; use static require or require_relative",
                    .{call.method},
                );
                return false;
            }

            if (call.receiver == null) {
                if (std.mem.eql(u8, call.method, "require")) {
                    return self.handleStaticRequire(source_id, call, .require, outgoing);
                }
                if (std.mem.eql(u8, call.method, "require_relative")) {
                    return self.handleStaticRequire(source_id, call, .require_relative, outgoing);
                }
                if (std.mem.eql(u8, call.method, "load") and !load_shadowed) {
                    try self.setDiagnostic(
                        .unsupported_dynamic_load,
                        caller_path,
                        call.loc,
                        "dynamic loading via 'load' is not supported; use static require or require_relative",
                        .{},
                    );
                    return false;
                }
                if (std.mem.eql(u8, call.method, "autoload")) {
                    try self.setDiagnostic(
                        .unsupported_dynamic_load,
                        caller_path,
                        call.loc,
                        "dynamic loading via 'autoload' is not supported; use static require or require_relative",
                        .{},
                    );
                    return false;
                }
            }
        }

        if (call.receiver) |r| {
            if (!try self.scanNode(source_id, r, load_shadowed, outgoing)) return false;
        }
        for (call.args) |arg| {
            if (!try self.scanNode(source_id, arg, load_shadowed, outgoing)) return false;
        }
        if (call.block_arg) |b| {
            if (!try self.scanNode(source_id, b, load_shadowed, outgoing)) return false;
        }
        if (call.block) |b| {
            if (!try self.scanNode(source_id, b, load_shadowed, outgoing)) return false;
        }
        return true;
    }

    fn handleStaticRequire(
        self: *LoaderState,
        source_id: SourceId,
        call: *ast.CallNode,
        kind: LoadKind,
        outgoing: *std.ArrayList(usize),
    ) error{OutOfMemory}!bool {
        const caller_path = self.unit.sources.items[source_id].display_path;
        const kind_name: []const u8 = switch (kind) {
            .require => "require",
            .require_relative => "require_relative",
        };
        if (call.block != null or call.block_arg != null or call.args.len != 1 or call.args[0] != .string_literal) {
            try self.setDiagnostic(
                .unsupported_dynamic_load,
                caller_path,
                call.loc,
                "dynamic {s} is not supported; path must be a single string literal",
                .{kind_name},
            );
            return false;
        }

        const feature = call.args[0].string_literal.value;
        const resolved = switch (try self.resolveDependency(caller_path, call.loc, kind, feature)) {
            .found => |f| f,
            .failed => return false,
        };

        const arena = self.unit.arena.allocator();
        const feature_copy = try arena.dupe(u8, feature);

        if (self.unit.by_real_path.get(resolved.real_path)) |existing_id| {
            const is_cycle = self.isActive(existing_id);
            if (is_cycle) self.unit.has_cycles = true;
            if (existing_id == 0) self.unit.entry_required = true;
            const edge_idx = self.unit.edges.items.len;
            try self.unit.edges.append(self.allocator, .{
                .from = source_id,
                .to = existing_id,
                .call = call,
                .kind = kind,
                .feature = feature_copy,
                .loc = call.loc,
                .is_cycle = is_cycle,
                .is_duplicate = true,
            });
            try self.unit.call_edges.put(@intFromPtr(call), edge_idx);
            try outgoing.append(self.allocator, edge_idx);
            return true;
        }

        // Reserve the edge slot before recursing so `edges` keeps discovery
        // order (parent edge precedes edges discovered inside the child).
        const edge_idx = self.unit.edges.items.len;
        const target_id = self.unit.sources.items.len;
        try self.unit.edges.append(self.allocator, .{
            .from = source_id,
            .to = target_id,
            .call = call,
            .kind = kind,
            .feature = feature_copy,
            .loc = call.loc,
            .is_cycle = false,
            .is_duplicate = false,
        });
        try self.unit.call_edges.put(@intFromPtr(call), edge_idx);
        try outgoing.append(self.allocator, edge_idx);

        const loaded_id = (try self.loadFile(resolved.display_path, null, false)) orelse return false;
        std.debug.assert(loaded_id == target_id);
        return true;
    }

    fn resolveDependency(
        self: *LoaderState,
        caller_path: []const u8,
        loc: ast.Location,
        kind: LoadKind,
        feature: []const u8,
    ) error{OutOfMemory}!ResolveResult {
        return switch (kind) {
            .require => self.resolveRequire(caller_path, loc, feature),
            .require_relative => self.resolveRequireRelative(caller_path, loc, feature),
        };
    }

    fn resolveRequire(
        self: *LoaderState,
        caller_path: []const u8,
        loc: ast.Location,
        feature: []const u8,
    ) error{OutOfMemory}!ResolveResult {
        if (feature.len == 0) {
            try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s}", .{feature});
            return .failed;
        }

        const ext = file.extname(feature);
        if (std.mem.eql(u8, ext, extension.suffix)) {
            try self.setDiagnostic(.unsupported_native_extension, caller_path, loc, "native extension '{s}' is not supported in AOT", .{feature});
            return .failed;
        }
        const has_source_ext = hasSourceExtension(ext);

        const scratch = self.scratch.allocator();
        const direct = try self.explicitPath(caller_path, loc, feature);
        if (self.diagnostic != null) return .failed;

        // Follow Fola's exact extension search order: `.fola`, then `.rb`.
        for (loading.source_extensions) |suffix| {
            if (direct) |base| {
                const candidate = if (has_source_ext)
                    base
                else
                    try std.fmt.allocPrint(scratch, "{s}{s}", .{ base, suffix });
                if (self.isSourceFile(candidate)) {
                    const real = file.realPath(self.options.io, scratch, candidate) catch {
                        try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s}", .{feature});
                        return .failed;
                    };
                    return .{ .found = .{ .display_path = candidate, .real_path = real } };
                }
            } else {
                const candidate = if (has_source_ext)
                    feature
                else
                    try std.fmt.allocPrint(scratch, "{s}{s}", .{ feature, suffix });
                if (try self.searchLoadPath(candidate)) |found_path| {
                    const real = file.realPath(self.options.io, scratch, found_path) catch {
                        try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s}", .{feature});
                        return .failed;
                    };
                    return .{ .found = .{ .display_path = found_path, .real_path = real } };
                }
            }
            if (has_source_ext) break;
        }

        // Check if a native extension exists at this path so we can give a clearer error.
        if (!has_source_ext) {
            if (direct) |base| {
                const native_candidate = try std.fmt.allocPrint(scratch, "{s}{s}", .{ base, extension.suffix });
                if (self.isSourceFile(native_candidate)) {
                    try self.setDiagnostic(.unsupported_native_extension, caller_path, loc, "native extension '{s}' is not supported in AOT", .{feature});
                    return .failed;
                }
            } else {
                const native_candidate = try std.fmt.allocPrint(scratch, "{s}{s}", .{ feature, extension.suffix });
                if (try self.searchLoadPath(native_candidate)) |_| {
                    try self.setDiagnostic(.unsupported_native_extension, caller_path, loc, "native extension '{s}' is not supported in AOT", .{feature});
                    return .failed;
                }
            }
        }

        // `$LOAD_PATH` files shadow builtin libraries; only check builtins after
        // `$LOAD_PATH` lookup fails (matching `eval.zig` and `vm.zig`).
        if (direct == null) {
            if (loading.builtinName(feature)) |builtin_name| {
                try self.setDiagnostic(.unsupported_builtin_feature, caller_path, loc, "builtin library '{s}' is not supported in AOT", .{builtin_name});
                return .failed;
            }
        }

        try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s}", .{feature});
        return .failed;
    }

    fn resolveRequireRelative(
        self: *LoaderState,
        caller_path: []const u8,
        loc: ast.Location,
        feature: []const u8,
    ) error{OutOfMemory}!ResolveResult {
        if (feature.len == 0) {
            try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s}", .{feature});
            return .failed;
        }

        const scratch = self.scratch.allocator();
        const dir = file.dirname(caller_path);
        const cwd = file.currentPath(self.options.io, scratch) catch {
            try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s}", .{feature});
            return .failed;
        };

        const full = file.expandPath(scratch, feature, dir, cwd, self.options.home_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHomeDirectory => {
                try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s} (couldn't find home directory)", .{feature});
                return .failed;
            },
        };

        const ext = file.extname(full);
        if (std.mem.eql(u8, ext, extension.suffix)) {
            try self.setDiagnostic(.unsupported_native_extension, caller_path, loc, "native extension '{s}' is not supported in AOT", .{feature});
            return .failed;
        }
        const has_source_ext = hasSourceExtension(ext);

        for (loading.source_extensions) |suffix| {
            const candidate = if (has_source_ext)
                full
            else
                try std.fmt.allocPrint(scratch, "{s}{s}", .{ full, suffix });
            if (self.isSourceFile(candidate)) {
                const real = file.realPath(self.options.io, scratch, candidate) catch {
                    try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s}", .{feature});
                    return .failed;
                };
                return .{ .found = .{ .display_path = candidate, .real_path = real } };
            }
            if (has_source_ext) break;
        }

        if (!has_source_ext) {
            const native_candidate = try std.fmt.allocPrint(scratch, "{s}{s}", .{ full, extension.suffix });
            if (self.isSourceFile(native_candidate)) {
                try self.setDiagnostic(.unsupported_native_extension, caller_path, loc, "native extension '{s}' is not supported in AOT", .{feature});
                return .failed;
            }
        }

        try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s}", .{feature});
        return .failed;
    }

    fn explicitPath(self: *LoaderState, caller_path: []const u8, loc: ast.Location, name: []const u8) error{OutOfMemory}!?[]const u8 {
        if (file.isAbsolute(name) or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
            std.mem.startsWith(u8, name, "./") or std.mem.startsWith(u8, name, "../"))
        {
            return name;
        }
        if (name.len > 0 and name[0] == '~') {
            const scratch = self.scratch.allocator();
            const cwd = file.currentPath(self.options.io, scratch) catch {
                try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s}", .{name});
                return null;
            };
            const expanded = file.expandPath(scratch, name, null, cwd, self.options.home_dir) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoHomeDirectory => {
                    try self.setDiagnostic(.unresolved_dependency, caller_path, loc, "cannot load such file -- {s} (couldn't find home directory)", .{name});
                    return null;
                },
            };
            return expanded;
        }
        return null;
    }

    fn searchLoadPath(self: *LoaderState, candidate: []const u8) error{OutOfMemory}!?[]const u8 {
        const scratch = self.scratch.allocator();
        for (self.options.lib_paths) |dir| {
            const joined = try file.join(scratch, &.{ dir, candidate });
            if (self.isSourceFile(joined)) return joined;
        }
        return null;
    }

    fn isSourceFile(self: *const LoaderState, path: []const u8) bool {
        return file.kindOf(self.options.io, path, true) == .file;
    }
};

fn hasSourceExtension(ext: []const u8) bool {
    for (loading.source_extensions) |e| {
        if (std.mem.eql(u8, ext, e)) return true;
    }
    return false;
}

/// Whether `node`'s direct statements define a method named `name` (used so
/// a user-defined `def load` is not mistaken for `Kernel#load`, matching
/// `eval.zig` and `vm.zig`).
fn scopeDefinesMethod(node: ast.Node, name: []const u8) bool {
    const stmts: []ast.Node = switch (node) {
        .program => |n| n.statements,
        .statements => |n| n.statements,
        .def => |n| return std.mem.eql(u8, n.name, name),
        else => return false,
    };
    for (stmts) |stmt| {
        if (stmt == .def and std.mem.eql(u8, stmt.def.name, name)) return true;
    }
    return false;
}

/// Extract the 1-based line number from `loader.parseSource`'s
/// `"{path}:{line}: {message}"` format.
fn extractLineFromSyntaxMessage(path: []const u8, message: []const u8) u32 {
    if (!std.mem.startsWith(u8, message, path)) return 1;
    const rest = message[path.len..];
    if (rest.len < 2 or rest[0] != ':') return 1;
    const end = std.mem.indexOfScalarPos(u8, rest, 1, ':') orelse return 1;
    return std.fmt.parseInt(u32, rest[1..end], 10) catch 1;
}

//------------------------------------------------------------------------------
// Unit tests
//------------------------------------------------------------------------------

const testing = std.testing;

const TestProject = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    tmp: std.testing.TmpDir,
    root: [:0]u8,

    fn init(allocator: std.mem.Allocator) !TestProject {
        const io = file.defaultIo();
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        return .{
            .allocator = allocator,
            .io = io,
            .tmp = tmp,
            .root = root,
        };
    }

    fn deinit(self: *TestProject) void {
        self.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *const TestProject, rel_path: []const u8, contents: []const u8) ![]u8 {
        if (std.fs.path.dirname(rel_path)) |dir| {
            try self.tmp.dir.createDirPath(self.io, dir);
        }
        try self.tmp.dir.writeFile(self.io, .{ .sub_path = rel_path, .data = contents });
        return std.fs.path.join(self.allocator, &.{ self.root, rel_path });
    }

    fn pathOf(self: *const TestProject, rel_path: []const u8) ![]u8 {
        return std.fs.path.join(self.allocator, &.{ self.root, rel_path });
    }
};

test "aot_loader: nested dependencies preserve pre-order load order and source identity" {
    const gpa = testing.allocator;
    var project = try TestProject.init(gpa);
    defer project.deinit();

    const main_path = try project.write("main.fola",
        \\puts "main-start"
        \\require_relative "sub/a"
        \\require "b"
        \\puts "main-end"
        \\
    );
    defer gpa.free(main_path);
    const a_path = try project.write("sub/a.fola",
        \\puts "a-start"
        \\require_relative "deep/c"
        \\puts "a-end"
        \\
    );
    defer gpa.free(a_path);
    const c_path = try project.write("sub/deep/c.rb", "puts \"c\"\n");
    defer gpa.free(c_path);
    const b_path = try project.write("lib/b.fola", "puts \"b\"\n");
    defer gpa.free(b_path);
    const lib_dir = try project.pathOf("lib");
    defer gpa.free(lib_dir);

    var res = try load(gpa, main_path, .{
        .io = project.io,
        .lib_paths = &.{lib_dir},
    });
    defer res.deinit(gpa);

    try testing.expect(res == .ok);
    const unit = &res.ok;
    try testing.expectEqual(@as(usize, 4), unit.sources.items.len);
    try testing.expectEqualStrings(main_path, unit.sources.items[0].real_path);
    try testing.expectEqualStrings(a_path, unit.sources.items[1].real_path);
    try testing.expectEqualStrings(c_path, unit.sources.items[2].real_path);
    try testing.expectEqualStrings(b_path, unit.sources.items[3].real_path);
    try testing.expect(unit.sources.items[0].is_entry);
    try testing.expect(!unit.sources.items[1].is_entry);
    try testing.expect(!unit.has_cycles);
    try testing.expectEqual(@as(usize, 3), unit.edges.items.len);
    try testing.expectEqual(@as(SourceId, 0), unit.edges.items[0].from);
    try testing.expectEqual(@as(SourceId, 1), unit.edges.items[0].to);
    try testing.expectEqual(@as(u32, 2), unit.edges.items[0].loc.line);
    try testing.expectEqual(@as(SourceId, 1), unit.edges.items[1].from);
    try testing.expectEqual(@as(SourceId, 2), unit.edges.items[1].to);
    try testing.expectEqual(@as(SourceId, 0), unit.edges.items[2].from);
    try testing.expectEqual(@as(SourceId, 3), unit.edges.items[2].to);
    try testing.expectEqual(LoadKind.require, unit.edges.items[2].kind);
}

test "aot_loader: prefers .fola over .rb and deduplicates repeated loads across path spellings" {
    const gpa = testing.allocator;
    var project = try TestProject.init(gpa);
    defer project.deinit();

    const main_path = try project.write("main.fola",
        \\require_relative "both"
        \\require_relative "both.fola"
        \\require_relative "./sub/../both"
        \\require_relative "both.rb"
        \\
    );
    defer gpa.free(main_path);
    const both_fola = try project.write("both.fola", "puts 1\n");
    defer gpa.free(both_fola);
    const both_rb = try project.write("both.rb", "puts 2\n");
    defer gpa.free(both_rb);
    // Ensure `./sub` exists so lexical/real paths match interpreter behavior.
    const sub_keep = try project.write("sub/keep.fola", "puts 0\n");
    defer gpa.free(sub_keep);

    var res = try load(gpa, main_path, .{ .io = project.io });
    defer res.deinit(gpa);

    try testing.expect(res == .ok);
    const unit = &res.ok;
    // main, both.fola, both.rb -> 3 unique files despite 4 require statements.
    try testing.expectEqual(@as(usize, 3), unit.sources.items.len);
    try testing.expectEqualStrings(both_fola, unit.sources.items[1].real_path);
    try testing.expectEqualStrings(both_rb, unit.sources.items[2].real_path);
    try testing.expectEqual(@as(usize, 4), unit.edges.items.len);

    // First load of both.fola is fresh; second and third are duplicates.
    try testing.expectEqual(@as(SourceId, 1), unit.edges.items[0].to);
    try testing.expect(!unit.edges.items[0].is_duplicate);
    try testing.expect(!unit.edges.items[0].is_cycle);

    try testing.expectEqual(@as(SourceId, 1), unit.edges.items[1].to);
    try testing.expect(unit.edges.items[1].is_duplicate);
    try testing.expect(!unit.edges.items[1].is_cycle);

    try testing.expectEqual(@as(SourceId, 1), unit.edges.items[2].to);
    try testing.expect(unit.edges.items[2].is_duplicate);
    try testing.expect(!unit.edges.items[2].is_cycle);

    // Explicit .rb loads both.rb as a distinct file.
    try testing.expectEqual(@as(SourceId, 2), unit.edges.items[3].to);
    try testing.expect(!unit.edges.items[3].is_duplicate);
}

test "aot_loader: detects mutual cycles and entry cycles consistently with Fola semantics" {
    const gpa = testing.allocator;
    var project = try TestProject.init(gpa);
    defer project.deinit();

    const main_path = try project.write("main.fola",
        \\require_relative "a"
        \\
    );
    defer gpa.free(main_path);
    const a_path = try project.write("a.fola",
        \\puts "a"
        \\require_relative "b"
        \\
    );
    defer gpa.free(a_path);
    const b_path = try project.write("b.fola",
        \\puts "b"
        \\require_relative "a"
        \\require_relative "main"
        \\
    );
    defer gpa.free(b_path);

    var res = try load(gpa, main_path, .{ .io = project.io });
    defer res.deinit(gpa);

    try testing.expect(res == .ok);
    const unit = &res.ok;
    try testing.expectEqual(@as(usize, 3), unit.sources.items.len);
    try testing.expect(unit.has_cycles);
    try testing.expect(unit.entry_required);
    try testing.expectEqual(@as(usize, 4), unit.edges.items.len);

    // b -> a is a cycle.
    try testing.expectEqual(@as(SourceId, 2), unit.edges.items[2].from);
    try testing.expectEqual(@as(SourceId, 1), unit.edges.items[2].to);
    try testing.expect(unit.edges.items[2].is_cycle);
    try testing.expect(unit.edges.items[2].is_duplicate);

    // b -> main is also a cycle back to the entry file.
    try testing.expectEqual(@as(SourceId, 2), unit.edges.items[3].from);
    try testing.expectEqual(@as(SourceId, 0), unit.edges.items[3].to);
    try testing.expect(unit.edges.items[3].is_cycle);
    try testing.expect(unit.edges.items[3].is_duplicate);
}

test "aot_loader: rejects unresolved dependencies with source path and line" {
    const gpa = testing.allocator;
    var project = try TestProject.init(gpa);
    defer project.deinit();

    const main_path = try project.write("main.fola",
        \\puts 1
        \\require_relative "helper"
        \\
    );
    defer gpa.free(main_path);
    const helper_path = try project.write("helper.fola",
        \\puts 2
        \\puts 3
        \\require_relative "missing_leaf"
        \\
    );
    defer gpa.free(helper_path);

    var res = try load(gpa, main_path, .{ .io = project.io });
    defer res.deinit(gpa);

    try testing.expect(res == .err);
    try testing.expectEqual(DiagnosticKind.unresolved_dependency, res.err.kind);
    try testing.expectEqualStrings(helper_path, res.err.path);
    try testing.expectEqual(@as(u32, 3), res.err.line);
    try testing.expect(std.mem.indexOf(u8, res.err.message, "missing_leaf") != null);
}

test "aot_loader: rejects dynamic require, require_relative, load, and builtin libraries" {
    const gpa = testing.allocator;
    var project = try TestProject.init(gpa);
    defer project.deinit();

    const cases = [_]struct {
        source: []const u8,
        kind: DiagnosticKind,
        line: u32,
    }{
        .{ .source = "name = 1\nrequire name\n", .kind = .unsupported_dynamic_load, .line = 2 },
        .{ .source = "require_relative \"a\" + \"b\"\n", .kind = .unsupported_dynamic_load, .line = 1 },
        .{ .source = "puts 1\nload \"other.fola\"\n", .kind = .unsupported_dynamic_load, .line = 2 },
        .{ .source = "Kernel.require \"foo\"\n", .kind = .unsupported_dynamic_load, .line = 1 },
        .{ .source = "autoload :Foo, \"foo\"\n", .kind = .unsupported_dynamic_load, .line = 1 },
        .{ .source = "require \"json\"\n", .kind = .unsupported_builtin_feature, .line = 1 },
    };

    for (cases, 0..) |case, idx| {
        const name = try std.fmt.allocPrint(gpa, "case_{d}.fola", .{idx});
        defer gpa.free(name);
        const path = try project.write(name, case.source);
        defer gpa.free(path);

        var res = try load(gpa, path, .{ .io = project.io });
        defer res.deinit(gpa);
        try testing.expect(res == .err);
        try testing.expectEqual(case.kind, res.err.kind);
        try testing.expectEqualStrings(path, res.err.path);
        try testing.expectEqual(case.line, res.err.line);
    }
}

test "aot_loader: reports syntax errors inside required files with file and line" {
    const gpa = testing.allocator;
    var project = try TestProject.init(gpa);
    defer project.deinit();

    const main_path = try project.write("main.fola", "require_relative \"broken\"\n");
    defer gpa.free(main_path);
    const broken_path = try project.write("broken.fola", "x = 1\ndef (\n");
    defer gpa.free(broken_path);

    var res = try load(gpa, main_path, .{ .io = project.io });
    defer res.deinit(gpa);

    try testing.expect(res == .err);
    try testing.expectEqual(DiagnosticKind.syntax_error, res.err.kind);
    try testing.expectEqualStrings(broken_path, res.err.path);
    try testing.expectEqual(@as(u32, 2), res.err.line);
}

test "aot_loader: deduplicates symlinks and diamond dependencies in load order" {
    const gpa = testing.allocator;
    var project = try TestProject.init(gpa);
    defer project.deinit();

    const main_path = try project.write("main.fola",
        \\require_relative "a"
        \\require_relative "b"
        \\require_relative "c_link"
        \\
    );
    defer gpa.free(main_path);
    const a_path = try project.write("a.fola", "require_relative \"c\"\n");
    defer gpa.free(a_path);
    const b_path = try project.write("b.fola", "require_relative \"c\"\n");
    defer gpa.free(b_path);
    const c_path = try project.write("c.fola", "puts \"c\"\n");
    defer gpa.free(c_path);
    try project.tmp.dir.symLink(project.io, "c.fola", "c_link.fola", .{});

    var res = try load(gpa, main_path, .{ .io = project.io });
    defer res.deinit(gpa);

    try testing.expect(res == .ok);
    const unit = &res.ok;
    // Load order: main -> a -> c -> b (c deduplicated across b and symlink c_link).
    try testing.expectEqual(@as(usize, 4), unit.sources.items.len);
    try testing.expectEqualStrings(main_path, unit.sources.items[0].real_path);
    try testing.expectEqualStrings(a_path, unit.sources.items[1].real_path);
    try testing.expectEqualStrings(c_path, unit.sources.items[2].real_path);
    try testing.expectEqualStrings(b_path, unit.sources.items[3].real_path);
    try testing.expect(!unit.has_cycles);

    // Edges: main->a (new), a->c (new), main->b (new), b->c (dup), main->c_link (dup -> c).
    try testing.expectEqual(@as(usize, 5), unit.edges.items.len);
    try testing.expect(!unit.edges.items[1].is_duplicate);
    try testing.expectEqual(@as(SourceId, 2), unit.edges.items[3].to);
    try testing.expect(unit.edges.items[3].is_duplicate);
    try testing.expectEqual(@as(SourceId, 2), unit.edges.items[4].to);
    try testing.expect(unit.edges.items[4].is_duplicate);
}

test "aot_loader: resolves absolute, tilde, and shadowed builtin paths via load path rules" {
    const gpa = testing.allocator;
    var project = try TestProject.init(gpa);
    defer project.deinit();

    const home_dir = try project.pathOf("home");
    defer gpa.free(home_dir);
    const lib_dir = try project.pathOf("lib");
    defer gpa.free(lib_dir);

    const abs_path = try project.write("abs/tool.fola", "puts 1\n");
    defer gpa.free(abs_path);
    const home_file = try project.write("home/greet.fola", "puts 2\n");
    defer gpa.free(home_file);
    // A file named `json.fola` on `$LOAD_PATH` shadows the builtin `json` library.
    const json_file = try project.write("lib/json.fola", "puts 3\n");
    defer gpa.free(json_file);

    const main_src = try std.fmt.allocPrint(gpa,
        \\require "{s}"
        \\require "~/greet"
        \\require "json"
        \\
    , .{abs_path[0 .. abs_path.len - ".fola".len]});
    defer gpa.free(main_src);
    const main_path = try project.write("main.fola", main_src);
    defer gpa.free(main_path);

    var res = try load(gpa, main_path, .{
        .io = project.io,
        .lib_paths = &.{lib_dir},
        .home_dir = home_dir,
    });
    defer res.deinit(gpa);

    try testing.expect(res == .ok);
    const unit = &res.ok;
    try testing.expectEqual(@as(usize, 4), unit.sources.items.len);
    try testing.expectEqualStrings(abs_path, unit.sources.items[1].real_path);
    try testing.expectEqualStrings(home_file, unit.sources.items[2].real_path);
    try testing.expectEqualStrings(json_file, unit.sources.items[3].real_path);
}

test "aot_loader: rejects native extensions and preserves user-defined load methods" {
    const gpa = testing.allocator;
    var project = try TestProject.init(gpa);
    defer project.deinit();

    const native_name = try std.fmt.allocPrint(gpa, "lib/ext{s}", .{extension.suffix});
    defer gpa.free(native_name);
    const native_file = try project.write(native_name, "stub");
    defer gpa.free(native_file);
    const lib_dir = try project.pathOf("lib");
    defer gpa.free(lib_dir);

    const ext_main = try project.write("ext_main.fola", "require \"ext\"\n");
    defer gpa.free(ext_main);

    var ext_res = try load(gpa, ext_main, .{
        .io = project.io,
        .lib_paths = &.{lib_dir},
    });
    defer ext_res.deinit(gpa);
    try testing.expect(ext_res == .err);
    try testing.expectEqual(DiagnosticKind.unsupported_native_extension, ext_res.err.kind);
    try testing.expectEqual(@as(u32, 1), ext_res.err.line);

    const user_load_main = try project.write("user_load.fola",
        \\def load(x)
        \\  x
        \\end
        \\load("ok")
        \\
    );
    defer gpa.free(user_load_main);

    var user_res = try load(gpa, user_load_main, .{ .io = project.io });
    defer user_res.deinit(gpa);
    try testing.expect(user_res == .ok);
}

test "aot_loader: discovers static requires inside branches, loops, and expressions" {
    const gpa = testing.allocator;
    var project = try TestProject.init(gpa);
    defer project.deinit();

    const main_path = try project.write("main.fola",
        \\if require_relative("first")
        \\  puts require_relative("second")
        \\end
        \\i = 0
        \\while i < 1
        \\  require_relative "third"
        \\  i = i + 1
        \\end
        \\
    );
    defer gpa.free(main_path);
    const first_path = try project.write("first.fola", "puts 1\n");
    defer gpa.free(first_path);
    const second_path = try project.write("second.fola", "puts 2\n");
    defer gpa.free(second_path);
    const third_path = try project.write("third.fola", "puts 3\n");
    defer gpa.free(third_path);

    var res = try load(gpa, main_path, .{ .io = project.io });
    defer res.deinit(gpa);

    try testing.expect(res == .ok);
    const unit = &res.ok;
    try testing.expectEqual(@as(usize, 4), unit.sources.items.len);
    try testing.expectEqualStrings(first_path, unit.sources.items[1].real_path);
    try testing.expectEqualStrings(second_path, unit.sources.items[2].real_path);
    try testing.expectEqualStrings(third_path, unit.sources.items[3].real_path);
}
