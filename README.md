# Fola

[![CI](https://github.com/kamalogudah/fola/actions/workflows/ci.yml/badge.svg)](https://github.com/kamalogudah/fola/actions/workflows/ci.yml)

Fola is a Ruby-like programming language implemented in [Zig](https://ziglang.org/), leveraging [Prism](https://github.com/ruby/prism) (a Ruby parser written in C) for parsing via Zig's C interoperability.

> **Status**: Early development (Milestone 1: Foundation & Parsing). Source text parses through Prism into a printable Fola AST; the translator, type checker, bytecode compiler, and VM are being built incrementally over a 48-week roadmap.

---

## Table of Contents

- [Overview](#overview)
- [Getting Started](#getting-started)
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

The proposed annotation grammar and typing rules are specified in
[docs/type-system.md](docs/type-system.md). Source-level annotations are not
accepted by the current Prism frontend yet.

---

## Getting Started

From zero to a passing test suite in a few minutes. For the full guide with
platform-specific notes and troubleshooting, see
[docs/getting-started.md](docs/getting-started.md).

### Prerequisites

- [Zig](https://ziglang.org/download/) `0.16.0` or later
- `git` (for submodule management)
- GNU Readline development library (`libreadline-dev` on Debian/Ubuntu, `readline` with Homebrew)
- libffi development library (`libffi-dev` on Debian/Ubuntu, `libffi` with Homebrew)
- [Ruby](https://www.ruby-lang.org/) — any recent version; used once to generate Prism's template-based C sources
- No separate C toolchain needed — Zig's bundled clang compiles Prism's C sources

### Clone, build, test

```bash
# 1. Clone with the Prism submodule
git clone --recurse-submodules https://github.com/kamalogudah/fola.git
cd fola

# 2. Generate Prism's template-based C sources (once per checkout)
ruby vendor/prism/templates/template.rb

# 3. Build
zig build

# 4. Run the test suite
zig build test

# 5. Say hello
zig build run -- --version    # => Fola compiler (using Prism 1.9.0)
```

### Generate API documentation

```bash
zig-out/bin/fola doc --title "My API" -o doc lib/*.fola
zig-out/bin/fola doc --format markdown -o doc-markdown lib/*.fola
```

Open `doc/index.html` for browsable documentation with symbol links and search.
See [documentation extraction and generation](docs/documentation-extraction.md)
for supported annotations, references, and generator APIs.

### FolaSpec tests

Use `fola spec` to run `spec/**/*_spec.fola`, or pass selected files and
folders. FolaSpec supports nested `describe`/`context` groups, `it`, per-example
`before`/`after` hooks, lazy `let` helpers, and `subject`.
See [the FolaSpec guide](docs/folaspec.md) for examples and execution rules.
Run its focused regression tests with `zig build test-spec`.

### Interactive shell

Run `zig build run` or `zig-out/bin/fola` without arguments to start the REPL.
Expressions print their result with `=>`; variables and method definitions remain
available for the session. Incomplete expressions show a `...>` continuation prompt.
Use Readline's arrow keys and editing shortcuts to recall and edit input, and
Ctrl-D on an empty line to leave (or evaluate `exit`).

Tab completes session variables, constants, top-level methods and commands.
After a bound variable or constant, use `receiver.` and Tab to discover its
methods, without executing the receiver. Input uses syntax colors on ANSI
terminals; set `NO_COLOR=1` to disable them. Wrapped lines and non-ASCII input
use Readline's plain display to preserve cursor positioning.

Results use quoted, escaped strings and indented collections when they exceed
76 columns; deeply nested or cyclic values stop at eight levels with `...`.
Use `inspect expression` to display a value (including an object's fields),
`help` for shell commands, or `help String`, `help Array`, `help Hash` and
`help variable` to list methods. `load "file.fola"` evaluates a file each time
and makes its top-level methods and constants available in the session.

History is saved after each nonblank input line to `~/.fola_history`, retaining
up to 1,000 lines. Set `FOLA_HISTFILE` to choose another path. Multiline input is
stored as individual lines. Piped input also works, without prompts or history.
Run the focused tests with `zig build test-repl`.
After `zig build`, run `python3 tests/repl_terminal.py zig-out/bin/fola` to
check terminal prompts, arrow-key recall, and history across sessions.

### Packages (Folagems)

`zig build` also installs `zig-out/bin/folagem`. Run `folagem init hello` to
create a package scaffold, then edit its JSON `fola.gemspec` and run
`folagem install` inside the package to resolve dependencies and write `fola.lock`.
`folagem install <name>` installs a specific package and its dependencies.
Use `folagem update` to refresh locked versions, and `folagem search <query>` or
`folagem publish` with a configured `FOLAGEM_REGISTRY`. Version constraints such
as `~> 1.0` and `>= 2.0` work with local stores and registries.
See the [package format and CLI guide](docs/folagem-format.md) for metadata,
registry configuration, loading installed libraries, and current limitations.

### Profile a program

`require 'profile'` adds a built-in profiler. It reports the hottest
functions (calls, self and total time, and sampled hotspots), which functions
allocate the most memory, and how many objects of each class were created:

```ruby
require 'profile'

Profile.start
# ... code to profile ...
Profile.stop
Profile.print_report
```

To profile a whole program, run it with `fola run --profile=profile.html
app.fola`. That writes an HTML report with the hotspots, a flame graph and the
allocation tables. `--profile=app.folded` writes collapsed stacks for
`flamegraph.pl`, and a bare `--profile` prints the text report to stderr.

See [Profiling](docs/profiling.md) for the report, `Profile.result`'s raw
data, and what is measured.

### Logging and observability

`require 'fola/logger'` adds structured JSON logging, OpenTelemetry tracing,
Prometheus metrics, and health checks:

```ruby
require 'fola/logger'

logger = Fola::Logger.new("myapp")
logger.info "Starting up", version: "1.0.0", env: "production"
# {"timestamp":"2024-01-15T10:30:00Z","level":"INFO","message":"Starting up","version":"1.0.0","env":"production"}

Fola::Telemetry.tracer("myapp").in_span("boot") { logger.info "traced" } # adds trace_id/span_id
Fola::Metrics.counter(:boots_total).increment
Fola::Health.check(:database) { DB.connection.execute("SELECT 1") }
```

See [Logging and observability](docs/observability.md) for levels,
rotation, exporters, and the `/metrics` and health endpoints.

### Sandbox untrusted code

Sandbox mode denies file changes, processes, network access, and native
code. Run a whole program sandboxed with `fola run` options, or one block
with `Fola::Sandbox.run`:

```sh
fola run --sandbox untrusted.fola
fola run --sandbox-root=./data --sandbox-writable --allow-net=localhost untrusted.fola
```

```ruby
require 'fola/sandbox'

Fola::Sandbox.run(root: "jail", network: ["api.example.com:443"]) do
  File.read("jail/input.txt")   # allowed
  File.delete("jail/input.txt") # SecurityError: filesystem change denied by sandbox
end

$SAFE = 1
File.read(ARGV[0])              # SecurityError: Insecure operation - File.read
```

See [Sandbox mode and taint checking](docs/security.md) for the filesystem
root, network allow lists, taint tracking, and what each `$SAFE` level
denies.

### Hash, sign, and generate secrets

```ruby
Fola::Crypto::SHA256.hexdigest("hello")         # => "2cf24dba…9824"
Fola::Crypto::HMAC.hexdigest(:sha256, key, body)
Fola::Crypto.secure_compare(signature, expected) # constant-time

hash = Fola::Crypto::Password.create(password)  # Argon2id PHC string
Fola::Crypto::Password.verify(attempt, hash)     # => true / false

Random::Secure.hex(32)   # 64 hex digits from the OS's CSPRNG
Random::Secure.uuid
```

See [Cryptography and secure random](docs/crypto.md).

### Translate and pluralize

```ruby
require 'fola/i18n'

I18n.locale = :de
I18n.load_path << "locales/de.yml"     # or .json, or a directory

I18n.t("hello")                        # => "Hallo"
I18n.t("messages.count", count: 5)     # => "5 Nachrichten" (CLDR plural rules)
I18n.t(:greeting, name: "Ada")         # => "Hallo, Ada!"  ("Hallo, %{name}!")

I18n.locale = I18n.detect_locale(env["HTTP_ACCEPT_LANGUAGE"])

I18n.l(Date.today, format: :long)      # => "5. März 2026"
I18n.format_currency(1234.5)           # => "1.234,50 €"
I18n.sort(%w[öga zebra åsna], locale: :sv)  # => ["zebra", "åsna", "öga"] (ICU)
```

See [Internationalization](docs/i18n.md) for locale detection, fallbacks,
plural rules, loading translations, localized dates and numbers, and ICU
collation and normalization.

### Compile to a standalone executable

`folac` compiles a script into a single native executable that runs without
Fola installed. It can cross-compile to Linux and macOS on x86_64 and aarch64,
and to WebAssembly:

```bash
zig-out/bin/folac --target x86_64-linux --release --static -o myapp myapp.fola
zig-out/bin/folac --target aarch64-macos --release -o myapp-mac myapp.fola
```

`--static` links nothing at all (musl), `--release` uses the optimized,
stripped runtime, and `--upx` compresses the result. Build the release and
cross-target runtimes with `zig build runtimes -Druntime-targets=all`, and
install everything with `scripts/install.sh`. See
[Compilation and distribution](docs/compilation.md).

### Compile to WebAssembly

`zig build` also installs `zig-out/bin/fola-wasi.wasm`, the interpreter built
for `wasm32-wasi`. `fola build` compiles a script into a standalone module
that runs on wasmtime, wasmer, Node's `node:wasi`, or any other WASI host:

```bash
zig-out/bin/fola build --target wasm32-wasi -o app.wasm app.fola
wasmtime --dir . app.wasm
```

`require 'wasi'` adds `WASI::File`, `WASI.environ`, `WASI.preopens` and the
rest of the WASI interface. See [WebAssembly target](docs/webassembly.md)
for how modules are built, how paths map onto preopened directories, and what
WASI can't do.

For the browser, `--target web` builds on `zig-out/bin/fola-web.wasm`, and the
`JS` module reaches the page's JavaScript and DOM:

```ruby
require 'js'

button = JS.document.createElement("button")
button.textContent = "Click me"
button.addEventListener("click") { |event| puts "clicked" }
JS.document.body.appendChild(button)
```

```bash
zig-out/bin/fola build --target web -o site/app.html app.fola
python3 -m http.server -d site    # open http://localhost:8000/app.html
```

There is also a playground that runs Fola in the browser:
`zig build playground`, then serve `zig-out/playground` the same way.

### Your first parse

```bash
echo '42' > hello.fola
zig build run -- parse hello.fola
# => --- Fola AST ---
# => Integer(42)
```

### Debug a running script

Run a script with `zig build run -- run hello.fola`. Add `debugger` or
`binding.irb` at a point where execution should pause. The `(fola)` prompt
evaluates one expression at a time in a snapshot of the current locals;
`continue` or `exit` resumes the script. `binding.eval("expression")` can
evaluate a string without opening the prompt. `caller` returns readable call
sites, and `caller_locations` returns objects with `path`, `lineno`, `label`,
and `to_s` methods. Uncaught exceptions print those call sites to stderr.

Or run the first parse test directly (it lives in `src/compiler/prism.zig`,
reusing the `libprism.a` produced by `zig build`):

```bash
zig test src/compiler/prism.zig -I vendor/prism/include -L zig-out/lib -lprism -lc \
  --test-filter "end-to-end: parse and walk '1 + 2'"
```

### Experimental actors

The tree-walking runtime provides `Ractor` (also available as `Actor`). An
actor starts with a block, receives messages through `Ractor.receive`, and
sends results through `Ractor.yield` or its final block value:

```ruby
worker = Ractor.new do
  value = Ractor.receive
  Ractor.yield(value * 2)
end
worker.send(21)
puts worker.take # 42
```

`Ractor.new` can pass copied arguments to the block. Messages and results copy
strings, arrays, and hashes recursively; numbers, symbols, booleans, and `nil`
also pass. Actor handles may be sent so actors can address each other. Other
objects and cyclic collections raise `Ractor::IsolationError`. The actor block
cannot access the creator's local variables, functions, constants, or mutable
runtime globals. They cannot access `Thread` or synchronization classes or
reopen shared classes. Actors currently run on the tree walker under its existing
thread scheduler; the bytecode VM does not implement this API yet.

---

## Architecture

> For the full architecture overview — compiler pipeline diagram with
> per-stage status, memory model, module map, and build graph — see
> [docs/architecture.md](docs/architecture.md).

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

The project is in its first milestone (Foundation & Parsing). The pipeline runs from source text to a printed Fola AST, but does not yet execute code. What exists today:

- `src/compiler/prism.zig` — C bindings for the Prism core API: parsing, diagnostics, node introspection (see [docs/prism-bindings.md](docs/prism-bindings.md))
- `src/compiler/ast.zig` — Fola AST node definitions (arena-allocated tagged unions) with a pretty-printer
- `src/compiler/translator.zig` — Prism-to-Fola AST translator (**partial**: literals and simple structure translate; some node kinds are placeholders)
- `src/main.zig` — CLI with `parse <file>` (prints the Fola AST) and `--version`
- `build.zig` — compiles Prism once into `libprism.a`, plus the `fola` executable and `libfola.a`

Active work (see [GitHub Issues](https://github.com/kamalogudah/fola/issues)) is focused on:

1. Completing the Prism-to-Fola AST translator
2. Designing the optional type checker
3. Defining the bytecode instruction set

---

## Prerequisites

See [Getting Started](#getting-started) above for the short list, or
[docs/getting-started.md](docs/getting-started.md) for platform-specific
install instructions. In brief: Zig `0.16.0+`, `git`, and any recent Ruby —
Zig's bundled clang compiles Prism, so no separate C toolchain is required.
Readline and libffi development headers and libraries must also be installed.

---

See [C FFI](docs/ffi.md) for loading shared libraries and binding C functions.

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

After completing the [Getting Started](#getting-started) steps (clone,
submodules, template generation):

```bash
# Build the fola executable (also libprism.a, libfola.a, fola-wasi.wasm and
# fola-web.wasm; pass -Dwasm=false to skip the WebAssembly runtimes)
zig build

# Just the WebAssembly runtimes: zig-out/bin/fola-wasi.wasm, fola-web.wasm
zig build wasm
zig build web

# The web playground, in zig-out/playground
zig build playground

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
# Run all tests (five test binaries: library, CLI, prism, ast, translator)
zig build test

# Run with leak detection
zig build test -Doptimize=Debug

# Verbose summary
zig build test --summary all

# Fuzz testing (experimental)
zig build test --fuzz
```

### Running a single test file

The parser tests in `src/compiler/prism.zig` can be run standalone, reusing
the `libprism.a` produced by `zig build`:

```bash
# All Prism binding tests
zig test src/compiler/prism.zig -I vendor/prism/include -L zig-out/lib -lprism -lc

# One named test
zig test src/compiler/prism.zig -I vendor/prism/include -L zig-out/lib -lprism -lc \
  --test-filter "parse simple integer literal"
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
│   │   ├── ast.zig              # AST definitions
│   │   ├── translator.zig       # Prism -> Fola AST (partial)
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
├── bench/                       # Fola-vs-Ruby benchmarks (bench/run.sh)
├── docs/                        # Documentation
│   ├── getting-started.md       # Dev environment setup guide
│   ├── architecture.md          # Compiler pipeline overview
│   └── prism-bindings.md        # Prism binding layer design & API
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

### Native extensions

Compile a Zig shared library with `fola extension build SOURCE.zig -o LIBRARY.so`,
then load it using `require './LIBRARY.so'`. See [the native extension guide](docs/native_extensions.md)
and [the Zig example](examples/native_math.zig) for ABI v2 values, class and method registration, and exceptions.
