# Fola

[![CI](https://github.com/kamalogudah/fola/actions/workflows/ci.yml/badge.svg)](https://github.com/kamalogudah/fola/actions/workflows/ci.yml)

Fola is a Ruby-like programming language implemented in [Zig](https://ziglang.org/), leveraging [Prism](https://github.com/ruby/prism) (a Ruby parser written in C) for parsing via Zig's C interoperability.

> **Status**: Early development. The project is currently a Zig scaffold. The compiler pipeline, AST, translator, and VM are being built incrementally over a 48-week roadmap.

---

## Table of Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Current Status](#current-status)
- [Prerequisites](#prerequisites)
- [Vendored Dependencies](#vendored-dependencies)
- [Building](#building)
- [Testing](#testing)
- [Project Roadmap](#project-roadmap)
- [File Structure](#file-structure)
- [Contributing](#contributing)
- [License](#license)

---

## Overview

Fola aims to combine the expressive, developer-friendly syntax of Ruby with the performance and safety characteristics of a systems language runtime. The implementation uses Zig as the host language because of its first-class C interoperability, explicit memory management, and cross-compilation capabilities.

### Key Design Decisions

| Decision | Rationale |
|----------|-----------|
| **Ruby-like syntax** | Familiar, expressive, optimized for developer happiness |
| **Zig as host** | Zero-cost abstractions, explicit memory control, excellent C FFI |
| **Prism for parsing** | Battle-tested Ruby parser maintained by the Ruby core team |
| **Bytecode VM** | Balance between compilation speed and runtime performance |
| **Arena allocation for AST** | Entire parse trees freed at once, no individual node tracking |
| **Optional gradual typing** | Type annotations where you want them, inference where you don't |

---

## Architecture

```
+-------------------------------------------------------------+
|                    Fola Toolchain                            |
+-------------------------------------------------------------+
|  folac (compiler)  |  fola (interpreter/VM)  |  fola-test   |
+-------------------------------------------------------------+
|                    Standard Library                          |
|  Core | Collections | IO | Net | Crypto | JSON | Regex | ...|
+-------------------------------------------------------------+
|                    Runtime / VM                              |
|  GC | JIT | FFI | Threading | Error Handling                |
+-------------------------------------------------------------+
|                    Compiler Pipeline                         |
|  Prism Parser -> Fola AST -> Type Checker -> Bytecode -> VM  |
+-------------------------------------------------------------+
```

### Compiler Pipeline

1. **Prism Parser** — Parses Ruby/Fola source into Prism's native AST
2. **Fola Translator** — Walks Prism AST and produces a Fola AST (arena-allocated, tagged unions)
3. **Type Checker** *(optional)* — Gradual type checking with inference
4. **Bytecode Compiler** — Emits a custom stack-based instruction set
5. **VM** — Executes bytecode with a mark-and-sweep GC, inline caches, and FFI hooks

### Bytecode Instruction Set (40+ opcodes)

- **Stack**: `PUSH_CONST`, `PUSH_LOCAL`, `POP`, `DUP`, `SWAP`
- **Arithmetic**: `ADD`, `SUB`, `MUL`, `DIV`, `MOD`, `POW`
- **Comparison**: `EQ`, `NEQ`, `LT`, `GT`, `LEQ`, `GEQ`
- **Control Flow**: `JUMP`, `JUMP_IF_FALSE`, `RETURN`
- **Calls**: `CALL`, `YIELD`, `RETURN_BLOCK`
- **Variables**: `SET_LOCAL`, `GET_IVAR`, `SET_IVAR`

---

## Current Status

The project is in its earliest phase. `build.zig` produces a `fola` executable and library module, but the runtime does not yet parse or execute Ruby-like code. Current scaffolding includes:

- `src/main.zig` — CLI entry point (placeholder)
- `src/root.zig` — Library exports (placeholder)
- `build.zig` — Zig build configuration

Active work (see [GitHub Issues](https://github.com/kamalogudah/fola/issues)) is focused on:

1. Integrating Prism as a `vendor/prism` git submodule
2. Writing Zig C bindings for the Prism core API
3. Designing the Fola AST with arena allocation
4. Building the Prism-to-Fola AST translator

---

## Prerequisites

- [Zig](https://ziglang.org/download/) `0.16.0` or later
- A C compiler toolchain (for building Prism)
- `git` (for submodule management)
- [Ruby](https://www.ruby-lang.org/) (any recent version; only used to generate Prism's template-based C sources)

---

## Vendored Dependencies

### Prism (`vendor/prism`)

The [Prism](https://github.com/ruby/prism) Ruby parser is vendored as a **git submodule** at `vendor/prism`, pinned to commit `70519ed7` on Prism's `main` branch.

> **Why not a stable release tag?** Fola uses Prism's arena allocator API
> (`pm_arena_new` / `pm_arena_free`), which only exists on Prism `main` and is
> not part of any stable release yet (latest stable `v1.9.0` predates it).
> Repin to a release tag once one ships with the arena API.

After cloning, populate the submodule with:

```bash
git submodule update --init --recursive
```

Or clone and initialize submodules in a single step:

```bash
git clone --recurse-submodules https://github.com/kamalogudah/fola.git
```

To update the pinned Prism version in the future:

```bash
cd vendor/prism
git fetch --tags
git checkout vX.Y.Z      # choose a stable release tag
cd ../..
git add vendor/prism     # record the new pin
```

### Generated Prism sources

Several Prism C sources (`node.c`, `diagnostic.c`, `serialize.c`, `tokens.c`,
`json.c`, `prettyprint.c`, `include/prism/ast.h`, ...) are **not committed** to
the Prism repository — they are generated from ERB templates. After checking
out (or updating) the submodule, generate them with:

```bash
ruby vendor/prism/templates/template.rb
```

This only needs a plain Ruby install (stdlib `erb`/`yaml`); CI runs the same
command before `zig build`.

---

## Building

```bash
# Clone with Prism submodule
git clone https://github.com/kamalogudah/fola.git
cd fola
git submodule update --init --recursive

# Generate Prism's template-based C sources (required once per checkout)
ruby vendor/prism/templates/template.rb

# Build the fola executable
zig build

# Run the executable
zig build run

# Run tests
zig build test
```

### Build Options

```bash
# Release build
zig build -Doptimize=ReleaseFast

# Cross-compile example
zig build -Dtarget=aarch64-macos
```

---

## Testing

Fola uses Zig's built-in test runner. Tests are written inline within source files.

```bash
# Run all tests
zig build test

# Run with leak detection
zig build test -Doptimize=Debug

# Fuzz testing (experimental)
zig build test --fuzz
```

---

## Project Roadmap

Fola is being built over a **48-week, 12-month, 4-quarter** roadmap:

| Quarter | Theme | Milestones |
|---------|-------|------------|
| **Q1** — Months 1-3 | Core Language | Foundation & Parsing, Interpreter Core, Bytecode VM & Performance |
| **Q2** — Months 4-6 | Standard Library | Core Stdlib, I/O & System, Advanced Collections & Data |
| **Q3** — Months 7-9 | Advanced Features & Tooling | Type System & Safety, Developer Tooling, FFI & Native Integration |
| **Q4** — Months 10-12 | Ecosystem & Production | Web Framework & Networking, Production Readiness, Ecosystem Launch |

See [`fola_plan.md`](fola_plan.md) for the complete week-by-week breakdown.

### 12 Monthly Milestones

| # | Milestone | Target Date |
|---|-----------|-------------|
| 1 | Month 1: Foundation & Parsing | 2026-08-30 |
| 2 | Month 2: Interpreter Core | 2026-09-27 |
| 3 | Month 3: Bytecode VM & Performance | 2026-10-25 |
| 4 | Month 4: Core Standard Library | 2026-11-22 |
| 5 | Month 5: I/O & System | 2026-12-20 |
| 6 | Month 6: Advanced Collections & Data | 2027-01-17 |
| 7 | Month 7: Type System & Safety | 2027-02-14 |
| 8 | Month 8: Developer Tooling | 2027-03-14 |
| 9 | Month 9: FFI & Native Integration | 2027-04-11 |
| 10 | Month 10: Web Framework & Networking | 2027-05-09 |
| 11 | Month 11: Production Readiness | 2027-06-06 |
| 12 | Month 12: Ecosystem Launch | 2027-07-04 |

Track progress in the [Fola Language Roadmap project board](https://github.com/users/kamalogudah/projects/4).

---

## File Structure

```
fola/
├── build.zig                    # Zig build configuration
├── build.zig.zon                # Package manifest
├── fola_plan.md                 # 48-week development roadmap
├── README.md                    # This file
│
├── src/
│   ├── main.zig                 # CLI entry point
│   ├── root.zig                 # Library exports
│   │
│   ├── compiler/                # Compiler pipeline
│   │   ├── prism.zig            # Prism C bindings
│   │   ├── ast.zig              # AST definitions (planned)
│   │   ├── translator.zig       # Prism -> Fola AST (planned)
│   │   ├── type_checker.zig     # Optional type checking (planned)
│   │   ├── bytecode.zig         # Bytecode definitions (planned)
│   │   ├── compiler.zig         # AST -> Bytecode (planned)
│   │   └── optimizer.zig        # Bytecode optimization (planned)
│   │
│   ├── vm/                      # Virtual machine & runtime
│   │   ├── vm.zig               # VM core (planned)
│   │   ├── value.zig            # Runtime values (planned)
│   │   ├── object.zig           # Object model (planned)
│   │   ├── gc.zig               # Garbage collector (planned)
│   │   ├── frame.zig            # Stack frames (planned)
│   │   ├── instructions.zig     # Opcode definitions (planned)
│   │   └── builtins.zig         # Built-in functions (planned)
│   │
│   ├── stdlib/                  # Standard library (planned)
│   ├── tools/                   # REPL, debugger, profiler (planned)
│   └── util/                    # String interner, error reporter (planned)
│
├── stdlib/                      # Fola-source standard library (planned)
│   ├── folaspec/                # Testing framework
│   ├── folaweb/                 # Web framework
│   ├── foladb/                  # ORM
│   └── folacli/                 # CLI framework
│
├── test/                        # Test suites
├── docs/                        # Documentation
├── tools/                       # Package manager (folagem)
└── vendor/
    └── prism/                   # Prism parser submodule
```

---

## Contributing

Contributions are welcome as the project matures. For now, the project is in heavy foundational work. Please:

1. Check the [GitHub Issues](https://github.com/kamalogudah/fola/issues) for open tasks
2. Review the [Project Board](https://github.com/users/kamalogudah/projects/4) for roadmap alignment
3. Read [`fola_plan.md`](fola_plan.md) before proposing features

The project follows a **fat-models-over-service-objects** philosophy and uses **Minitest + fixtures** for testing (per 37signals conventions).

---

## License

MIT License — see LICENSE file for details.

---

*Fola — a Ruby-like language implemented in Zig, leveraging Prism for parsing.*
