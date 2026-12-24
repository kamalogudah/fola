# Fola ahead-of-time compilation

## Goal

Add an opt-in mode that compiles a Fola program into a native executable using
the Zig toolchain. A user should be able to build an executable and run it
without installing Fola:

```sh
fola build --aot hello.fola -o hello
./hello
```

The feature should take inspiration from [Spinel](https://github.com/matz/spinel):
analyzing a program as a whole, using inferred types to generate efficient
native code, and producing a standalone executable. Fola should keep its
existing interpreter and bytecode compiler. AOT is a separate compilation mode
that can grow in language coverage over time.

“Using Zig” means Fola emits Zig source and invokes the Zig compiler to build
the executable. Fola does not need to bind directly to LLVM. If LLVM output is
desired, the Zig compiler can be configured to use its LLVM backend. This keeps
target selection, object generation, and linking in the Zig toolchain and avoids
introducing a second compiler API into Fola.

## Current starting point

Fola already has several pieces an AOT compiler can reuse:

- Prism parsing and the Prism-to-Fola AST translator.
- A type inference pass and a checker for annotated types.
- A bytecode compiler and VM, plus a tree-walking evaluator for fallback.
- A runtime value model, garbage-collected heap, builtins, and native FFI.
- A Zig build that creates native and WebAssembly runtimes.

Today, `folac` and `fola build` make standalone files by appending the source
program to an interpreter runtime. That is convenient and portable, but it is
not native code generation for the Fola program. The current inference pass is
best-effort and local; it is not yet the whole-program, interprocedural analysis
needed for Spinel-style specialization.

## Proposed pipeline

```text
Fola source
    │
    ▼
Prism parse and AST translation
    │
    ▼
Program loader and dependency discovery
    │
    ▼
Whole-program analysis
    │  types, call targets, captures, constants, unsupported constructs
    ▼
AOT lowering
    │  specialized Zig for known types; runtime calls for dynamic operations
    ▼
Generated Zig source + Fola runtime support
    │
    ▼
zig build-exe (target, optimization, link options)
    │
    ▼
Standalone native executable
```

Analysis and lowering should operate on the same in-memory program model. Do
not serialize inferred types into an intermediate file between those phases.
Generated Zig source can be kept in a temporary build directory for debugging
or written to a requested path with an emit option.

## Compiler and runtime design

### Program loading

Build a program-wide compilation unit that starts from the entry script and
resolves `require`-style dependencies using Fola's existing loading rules. Track
each loaded file once, preserve source paths and locations for diagnostics, and
make load order explicit. Compilation must report unresolved dependencies
before invoking Zig. Dynamic loading can initially be outside the supported AOT
subset.

### Whole-program analysis

Add an AOT analysis layer rather than trying to stretch the current local
inference pass into a whole-program optimizer in one step. It should collect
method definitions and call sites, propagate argument and return types to a
fixed point, and record the result per expression or operation. It should also
track local-variable unions, constants, captured variables, and whether a call
target is statically known.

Use explicit type states such as `known(T)`, `union(T...)`, and `dynamic`.
Widening to `dynamic` must be safe and visible in optional diagnostics. Never
generate an unchecked native operation based on an inference guess. For a
dynamic operation, call the Fola runtime's general operation or emit a
diagnostic if that operation is outside the supported AOT runtime.

The first analyzer can be conservative: if a program cannot be safely
specialized, it uses dynamic runtime calls. Later work can improve precision
without changing the language's behavior.

### Zig code generation

Create a backend that maps supported Fola AST nodes into valid Zig source. Keep
it separate from the bytecode compiler and make its input the analyzed program
model. Generate deterministic names, preserve source locations in comments or a
source map, and compile generated files in a dedicated temporary directory.

The first backend should favor correctness and simple generated code over
aggressive optimization:

- Lower integer and floating-point literals and operations to Zig values when
  their Fola types are known.
- Lower branches, loops, local bindings, and statically resolved function calls
  directly.
- Lower strings, arrays, hashes, and other heap objects through runtime APIs.
- Represent uncertain or union values with a tagged Fola value and dispatch
  through runtime helpers.
- Route exceptions, method lookup, and other dynamic behavior through the
  runtime until native lowering has full semantic coverage.

### Current AOT compatibility slice

The MVP backend supports integer literals and arithmetic (`+`, `-`, `*`, `/`,
`%`), local integer variables, integer comparisons, `if`/`else`, `while`, and
`puts`/`print` of integer expressions or string literals. String output is
emitted as byte data, so escapes and non-UTF-8 source bytes are not interpreted
again by the generated Zig compiler. Arrays, hashes, symbols, dynamic string
operations, methods, classes, exceptions, and blocks remain unsupported until
generated code can call the shared Fola value/runtime APIs. Unsupported input
must produce a source-located diagnostic rather than a partial executable.
Integer arithmetic outside signed 64-bit range remains outside the MVP parity
guarantee.

Zig integer operations must preserve the selected Fola integer behavior,
including overflow and arbitrary-precision promotion. The backend must not
silently inherit Zig's different overflow semantics.

### Runtime reuse

Avoid creating a second implementation of Fola's object model. Define a small,
stable AOT runtime interface that generated Zig calls for allocation, values,
strings, collections, method dispatch, exceptions, and I/O. Reuse the existing
VM/runtime implementations where their APIs are suitable; refactor common
operations behind shared interfaces when that is cleaner than duplicating
logic.

The executable should statically include only the runtime pieces it needs when
possible. A fully dynamic program may need much of the runtime, while a simple
numeric program should not pay for networking, FFI, or unrelated builtins.
Dead-code elimination and runtime partitioning can be added after the first
correct end-to-end path.

### Zig invocation and artifacts

The Fola driver should invoke the Zig compiler with argument vectors, not shell
strings. It should pass through the selected target and optimization mode,
capture compiler diagnostics, and report a useful error if Zig is unavailable
or fails. Temporary files must be cleaned up on success and failure unless the
user requested that generated source be kept.

Cross-compilation should use Zig's target support. System libraries and native
FFI dependencies still need explicit target-aware linking; the AOT driver must
not assume host libraries are available for a cross target.

## User interface

An initial CLI could look like:

```sh
fola build --aot app.fola -o app
fola build --aot --target aarch64-linux app.fola -o app
fola build --aot --release app.fola -o app
fola build --aot --emit-zig app.fola -o app.zig
```

The exact option spelling can be settled when implementation starts. Keep the
existing `--target wasm32-wasi` behavior intact. AOT native mode should reject
incompatible options clearly, and should not silently fall back to bundling the
interpreter. An optional future `--aot=fallback` mode could permit unsupported
operations to call the embedded VM, but that requires a deliberate packaging
design and should not be part of the first milestone.

Recommended diagnostics include:

- `--emit-zig PATH` to inspect generated Zig.
- `--dump-types` to inspect inferred types and widenings.
- `--warn-dynamic` to show operations that use generic runtime dispatch.
- `--aot-verbose` to show the Zig command and build artifacts.

## Incremental milestones

### 1. End-to-end native prototype

Add the AOT CLI path, Zig subprocess driver, a small Zig code generator, and a
minimal runtime shim. Support integer literals and arithmetic, local variables,
comparisons, conditionals, loops, and simple top-level output. Produce and run a
standalone executable. Add a way to preserve generated Zig for inspection.

This phase proves the full path; it is not yet a general Fola compiler.

### 2. Typed functions and specialization

Add program-wide function collection, argument/return inference across calls,
recursion handling, and typed function lowering. Add dynamic-call fallback to
the runtime where it is semantically safe. Report inferred types and widening
so performance behavior is explainable.

### 3. Core Fola values and runtime behavior

Support strings, arrays, hashes, symbols, method dispatch, user-defined classes,
exceptions, and blocks in an ordered, test-driven way. Reuse runtime semantics
and establish parity tests against the interpreter for both results and errors.

### 4. Dependencies and native integration

Add static dependency discovery for `require`, package integration, command-line
arguments, environment access, file I/O, and the supported subset of FFI. Make
target-specific link requirements explicit. Define behavior for unsupported
dynamic loading and native extensions.

### 5. Optimization and broader compatibility

Improve interprocedural specialization, constant propagation, dead-code
removal, inlining, and runtime component selection. Expand language coverage
based on the compatibility suite and benchmarks. Keep compile-time, generated
source size, executable size, and runtime speed as separate measurements.

## Correctness and testing strategy

The interpreter is the behavioral reference for supported Fola programs. For
each AOT feature, run the same source through the interpreter and the generated
executable and compare stdout, stderr, exit status, and observable errors. Add
tests for boundary cases including integer overflow, nil values, union types,
recursive calls, exceptions, and mutation.

Maintain an explicit AOT compatibility list. Unsupported features should fail
at compile time with a source location and a clear explanation; they must not
produce a binary with silently different behavior. Track compile failures
separately from runtime mismatches.

Benchmarks should cover numeric loops, recursive functions, collection-heavy
code, and startup time. Compare against Fola's VM and interpreter. Do not assume
Spinel's reported performance numbers transfer to Fola: language semantics,
runtime design, and benchmark sets differ.

## Key decisions and risks

- **Generated Zig versus direct LLVM IR:** Generated Zig makes Zig the compiler
  and linker driver and keeps the implementation in Zig. Direct LLVM IR would
  require a separate LLVM integration and would not solve Fola runtime or
  semantic coverage.
- **Specialized code versus generic runtime calls:** Specialization can improve
  speed, but uncertain types and dynamic dispatch need a correct generic path.
  Correct fallback behavior should come before optimization.
- **Runtime reuse versus a new AOT runtime:** Reuse reduces semantic drift and
  gets useful behavior sooner. A slimmer dedicated runtime may eventually
  improve startup and binary size but risks duplicating semantics.
- **Language coverage:** Fola is Ruby-like and supports dynamic features. Full
  compatibility is a long-term scope; the compiler must publish its supported
  subset and fail explicitly outside it.
- **Build environment:** AOT compilation requires a Zig compiler at build time.
  The resulting executable should not require Zig or a Fola installation at
  run time.
- **Process invocation:** The compiler must use safe argument-based subprocess
  APIs, handle cancellation and failures, and avoid shell interpolation.

## Initial acceptance criteria

The first useful release is ready when:

1. `fola build --aot source.fola -o program` creates a native executable via
   Zig.
2. The generated executable runs without the Fola CLI or Zig installed.
3. The initial documented language subset has interpreter/AOT parity tests.
4. Unsupported syntax or semantics produce source-located diagnostics before
   an executable is installed.
5. Users can inspect generated Zig and see which values or operations require
   generic runtime calls.
6. Existing interpreter, bytecode, native bundle, and WebAssembly flows keep
   their current behavior.

## Reference

- [Spinel repository and architecture](https://github.com/matz/spinel)
- Fola's current compiler pipeline: `src/compiler/translator.zig`,
  `src/compiler/type_inference.zig`, `src/compiler/type_checker.zig`, and
  `src/compiler/compiler.zig`.
- Fola's current standalone native bundler: `src/compiler/native.zig` and
  `src/build_cli.zig`.
