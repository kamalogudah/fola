# Fola

[![CI](https://github.com/kamalogudah/fola/actions/workflows/ci.yml/badge.svg)](https://github.com/kamalogudah/fola/actions/workflows/ci.yml)

Fola is a Ruby-like programming language implemented in [Zig](https://ziglang.org/).
It parses source with [Prism](https://github.com/ruby/prism), the Ruby parser
written in C, through Zig's C interoperability. Fola follows Ruby (MRI)
behavior wherever it can, and ships a large standard library, a REPL, a
test framework, a package manager, and compilers for native executables
and WebAssembly.

> **Status: pre-release (`0.0.1`, unreleased).** Fola runs real programs.
> `fola run` parses with Prism, translates to the Fola AST, type-checks, and
> evaluates on a tree-walking interpreter with a conservative mark-and-sweep
> garbage collector, or, by default, on a bytecode compiler and VM (falling
> back to the tree walker for what the compiler can't handle yet). The VM
> avoids repeated AST interpretation for compiled code and can speed up
> compute-heavy programs, though bridged standard-library methods still run
> through the tree walker. Some Ruby
> syntax isn't supported yet and fails with `unsupported syntax`. See
> [Current status](#current-status).

---

## Table of contents

- [Quick start](#quick-start)
- [Toolchain](#toolchain)
- [Feature tour](#feature-tour)
- [Standard library](#standard-library)
- [Architecture](#architecture)
- [Current status](#current-status)
- [Building](#building)
- [Testing](#testing)
- [Benchmarks](#benchmarks)
- [Vendored dependencies](#vendored-dependencies)
- [Project layout](#project-layout)
- [Roadmap](#roadmap)
- [Contributing](#contributing)
- [License](#license)

---

## Quick start

For platform-specific notes and troubleshooting, see
[docs/getting-started.md](docs/getting-started.md).

### Prerequisites

- [Zig](https://ziglang.org/download/) `0.16.0` or later
- `git` (for the Prism submodule)
- GNU Readline development files (`libreadline-dev` on Debian/Ubuntu, `readline` with Homebrew)
- libffi development files (`libffi-dev` on Debian/Ubuntu, `libffi` with Homebrew)
- [Ruby](https://www.ruby-lang.org/), any recent version. It is only used once to generate Prism's template-based C sources.
- No separate C toolchain: Zig's bundled clang compiles Prism.

Some libraries are optional and loaded at runtime with `dlopen` only when a
script uses them: `libsqlite3` for `SQLite3`, and ICU for `I18n` collation
and normalization.

### Clone, build, test

```bash
git clone --recurse-submodules https://github.com/kamalogudah/fola.git
cd fola

ruby vendor/prism/templates/template.rb   # generate Prism sources (once per checkout)
zig build                                 # build everything into zig-out/
zig build test                            # run the test suite

zig-out/bin/fola --version                # => Fola compiler (using Prism 1.9.0)
```

### Run a program

```ruby
# hello.fola
class Greeter
  attr_reader :name

  def initialize(name)
    @name = name
  end

  def greet = "Hello, " + name + "!"
end

puts Greeter.new("Ada").greet
p [3, 1, 2].sort.map.with_index { |v, i| v * i }
```

```bash
zig-out/bin/fola run hello.fola
# Hello, Ada!
# [0, 2, 6]
```

Run `zig-out/bin/fola` with no arguments for the interactive shell.

---

## Toolchain

`zig build` installs these into `zig-out/bin/`:

| Binary | Purpose |
|--------|---------|
| `fola` | Interpreter, REPL, and the `spec`, `doc`, `build`, and `extension` tools |
| `folac` | Compiles a script into a standalone native executable or WebAssembly module |
| `folagem` | Package manager (init, install, update, search, publish, keygen) |
| `folagem-registry` | Package registry server (see [deploy/registry](deploy/registry/README.md)) |
| `fola-wasi.wasm` | The interpreter built for `wasm32-wasi` |
| `fola-web.wasm` | The interpreter built for the browser |

### `fola` commands

| Command | What it does |
|---------|--------------|
| `fola` | Start the REPL (piped input is evaluated without prompts) |
| `fola run [options] FILE [args]` | Run a program. Options: `-I DIR`, `--profile[=PATH]`, `--sandbox`, `--sandbox-root=DIR`, `--sandbox-writable`, `--allow-net=HOSTS`, `--safe=N` |
| `fola parse FILE` | Print the Fola AST |
| `fola spec [FILES/DIRS]` | Run FolaSpec tests (default `spec/**/*_spec.fola`) |
| `fola spec --mspec [FILES/DIRS]` | Run ruby/spec files (`*_spec.rb`) with the MSpec shim |
| `fola doc [options] FILES` | Generate HTML or Markdown API documentation |
| `fola build [options] FILE` | Compile to WebAssembly (`wasm32-wasi` or `web`) or other `folac` targets |
| `fola extension build SRC.zig -o LIB.so` | Build a native extension |
| `fola --version` | Print the version |

`FOLALIB` (colon-separated) adds to `$LOAD_PATH`. `FOLA_GC=0` turns off the
collector, `FOLA_GC_STATS=1` reports collections on exit, and
`FOLA_GC_STRESS=N` collects every N allocations.

---

## Feature tour

### Interactive shell

`fola` with no arguments starts a Readline REPL. Expressions print their
result with `=>`, variables and methods persist for the session, and
incomplete input continues on a `...>` prompt. Tab completes variables,
constants, methods, and `receiver.` method names without running the
receiver. Input is syntax-colored on ANSI terminals (`NO_COLOR=1` turns
this off). `inspect expr`, `help`, `help String`, and `load "file.fola"` are
built in. History goes to `~/.fola_history` (or `FOLA_HISTFILE`), up to
1,000 lines.

### Debugging

Put `debugger` or `binding.irb` in a script to pause at a `(fola)` prompt that
evaluates expressions against the current locals. `continue` or `exit`
resumes. `binding.eval`, `Kernel#eval`, `caller`, and `caller_locations` work
as in Ruby, and uncaught exceptions print their backtrace.

### Testing with FolaSpec

```ruby
describe Array do
  let(:items) { [3, 1, 2] }

  it "sorts" do
    expect(items.sort).to eq([1, 2, 3])
  end
end
```

`fola spec` supports nested `describe`/`context`, `before`/`after` hooks, lazy
`let`, `subject`, matchers, mocking, and coverage. See
[docs/folaspec.md](docs/folaspec.md).

### Running ruby/spec

The [ruby/spec](https://github.com/ruby/spec) suite is vendored as a git
submodule (with [ruby/mspec](https://github.com/ruby/mspec) beside it) and
measures how closely fola matches MRI. `fola spec --mspec` runs its files
against a small MSpec shim (`src/mspec/shim.rb`):

```bash
git submodule update --init vendor/ruby-spec vendor/mspec   # once
zig build

fola spec --mspec vendor/ruby-spec/core/array/first_spec.rb  # one file
fola spec --mspec vendor/ruby-spec/core/array                # a directory

scripts/rubyspec.py                                          # core + language
scripts/rubyspec.py -j 4 vendor/ruby-spec/core/string        # a subtree, 4 jobs
scripts/rubyspec.py --markdown report.md --json results.json
```

Each file prints one `MSPEC-RESULT file passed=N failed=N errored=N` line
followed by a line per failing example. `scripts/rubyspec.py` runs one process
per file, so a crash or hang costs one file, and reports files by outcome
(`pass`, `partial`, `loaderror`, `timeout`, `crash`), examples passed, and the
most common causes of failure. Running everything starts hundreds of
processes; lower `-j` on a small machine.

Current results and what is still pending are in
[ruby_spec_status.md](ruby_spec_status.md); how the runner works is in
[docs/ruby-spec.md](docs/ruby-spec.md).

### Packages (Folagems)

```bash
folagem init hello        # scaffold a package with a JSON fola.gemspec
folagem install           # resolve dependencies and write fola.lock
folagem update            # refresh locked versions
folagem search json       # query FOLAGEM_REGISTRY
folagem keygen            # create an Ed25519 signing key
folagem publish           # upload, signed with FOLAGEM_SIGNING_KEY
```

Version constraints such as `~> 1.0` and `>= 2.0` work with local stores and
registries. Downloads are checked against their SHA-256 checksum, and
`FOLAGEM_REQUIRE_SIGNATURES=1` rejects unsigned packages. See
[docs/folagem-format.md](docs/folagem-format.md) and
[deploy/registry](deploy/registry/README.md) for the registry server.

### API documentation

```bash
fola doc --title "My API" -o doc lib/*.fola
fola doc --format markdown -o doc-markdown lib/*.fola
```

Extracts RDoc/YARD-style comments into browsable HTML with symbol links and
search. See [docs/documentation-extraction.md](docs/documentation-extraction.md).

### Web apps, databases, and jobs

```ruby
require 'fola/web'

app = Fola::Web::Router.new do
  get "/users/:id" do |id|
    render "users/show", user: id
  end
end
```

`Fola::Web` is a Rack-style framework with an HTTP/1.1 parser, middleware,
routing, ERB-like templates, static files, and WebSockets
([docs/stdlib/web.md](docs/stdlib/web.md)). `SQLite3`, a `Fola::DB` ORM with
associations, validations, and migrations, and a `Redis` client are built in
([docs/databases.md](docs/databases.md)). `Fola::Jobs` adds Redis-backed
background jobs with retries, scheduling, and a dashboard
([docs/jobs.md](docs/jobs.md)). `Fola::CLI` is a Thor-like framework for
command-line apps ([docs/cli.md](docs/cli.md)).

### Gradual typing

The type syntax, inference engine, and checker exist, and `fola run` runs the
checker before evaluation. The Prism frontend doesn't accept annotation
syntax in source files yet, so annotated programs can't be written in
source yet. See [docs/type-system.md](docs/type-system.md).

### Profiling

```ruby
require 'profile'

Profile.start
# ... code to profile ...
Profile.stop
Profile.print_report
```

`fola run --profile=profile.html app.fola` writes an HTML report with
hotspots, a flame graph, and allocation tables. `--profile=app.folded` writes
collapsed stacks for `flamegraph.pl`. See [docs/profiling.md](docs/profiling.md).

### Logging and observability

```ruby
require 'fola/logger'

logger = Fola::Logger.new("myapp")
logger.info "Starting up", version: "1.0.0"
Fola::Telemetry.tracer("myapp").in_span("boot") { logger.info "traced" }
Fola::Metrics.counter(:boots_total).increment
Fola::Health.check(:database) { DB.connection.execute("SELECT 1") }
```

Structured JSON logs, OpenTelemetry tracing, Prometheus metrics, and health
checks. See [docs/observability.md](docs/observability.md).

### Sandboxing untrusted code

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
```

Taint checking and `$SAFE` levels are also supported. See
[docs/security.md](docs/security.md).

### Cryptography

```ruby
Fola::Crypto::SHA256.hexdigest("hello")
Fola::Crypto::HMAC.hexdigest(:sha256, key, body)
Fola::Crypto.secure_compare(signature, expected)   # constant-time
hash = Fola::Crypto::Password.create(password)     # Argon2id
Random::Secure.uuid
```

See [docs/crypto.md](docs/crypto.md).

### Internationalization

```ruby
require 'fola/i18n'

I18n.locale = :de
I18n.load_path << "locales/de.yml"
I18n.t("messages.count", count: 5)     # => "5 Nachrichten" (CLDR plural rules)
I18n.l(Date.today, format: :long)      # => "5. März 2026"
I18n.format_currency(1234.5)           # => "1.234,50 €"
I18n.sort(%w[öga zebra åsna], locale: :sv)  # ICU collation
```

See [docs/i18n.md](docs/i18n.md).

### Concurrency

`Thread`, `Mutex`, `ConditionVariable`, `Queue`, `SizedQueue`, `Fiber`, and an
experimental `Ractor` (also `Actor`) with copied, isolated messages:

```ruby
worker = Ractor.new do
  Ractor.yield(Ractor.receive * 2)
end
worker.send(21)
puts worker.take # 42
```

See [docs/concurrency.md](docs/concurrency.md).

### C FFI and native extensions

`FFI::Library` and `FFI::Struct` bind C functions, structs, and callbacks
through libffi ([docs/ffi.md](docs/ffi.md)). Native extensions written in Zig
or C build with `fola extension build` and load with `require './lib.so'`
([docs/native_extensions.md](docs/native_extensions.md),
[examples/native_math.zig](examples/native_math.zig), [include/fola_ext.h](include/fola_ext.h)).

### Standalone executables

```bash
folac --target x86_64-linux --release --static -o myapp myapp.fola
folac --target aarch64-macos --release -o myapp-mac myapp.fola
```

`folac` builds single-file executables that run without Fola installed, for
Linux and macOS on x86_64 and aarch64. `--static` links nothing (musl),
`--release` uses the optimized, stripped runtime, and `--upx` compresses the
result. Build cross-target runtimes with
`zig build runtimes -Druntime-targets=all`, and install everything with
`scripts/install.sh`. See [docs/compilation.md](docs/compilation.md).

### WebAssembly

```bash
fola build --target wasm32-wasi -o app.wasm app.fola
wasmtime --dir . app.wasm

fola build --target web -o site/app.html app.fola
python3 -m http.server -d site
```

WASI modules run on wasmtime, wasmer, Node's `node:wasi`, or any WASI host,
and `require 'wasi'` exposes the WASI interface. In the browser, `require 'js'`
reaches the page's JavaScript and DOM. `zig build playground` builds an
in-browser playground in `zig-out/playground`. See
[docs/webassembly.md](docs/webassembly.md).

---

## Standard library

Everything is built into the runtime, so no gems are needed. APIs follow
Ruby's, and each reference page lists what is implemented and where Fola
differs. The full index is [docs/stdlib/README.md](docs/stdlib/README.md).

| Area | Highlights |
|------|-----------|
| Core | `Kernel`, `Object`, `Integer` (arbitrary precision), `Float`, `Rational`, `Complex`, `String`, `Symbol`, `Array`, `Hash`, `Range`, `Enumerator` (incl. `lazy`), `Regexp` (NFA engine with named captures and lookaround), exceptions, `case`/`in` pattern matching |
| Collections | `Heap`, `PriorityQueue`, `SortedSet`, `SortedMap`, `LRUCache`, `Trie` |
| System | `File`, `Dir`, `FileUtils`, `Pathname`, `Tempfile`, `Process`, `Signal`, `ENV`, `Time`, `Date`, `DateTime` |
| Data | `JSON`, `YAML`, `CSV`, `INI`, `Marshal`, `PStore`, `DBM`, `SDBM` |
| Networking | `TCPSocket`, `TCPServer`, `UDPSocket`, `URI`, `Net::HTTP`, `Fola::Web` |
| Databases | `SQLite3`, `Fola::DB`, `Redis`, `Fola::Jobs` |
| Tooling | `Fola::CLI`, `Fola::Logger`, `Profile`, `FolaSpec`, `I18n`, `Fola::Crypto`, `Fola::Sandbox`, `FFI` |

---

## Architecture

```
source.fola
    │
    ▼
Prism (C, vendor/prism) ──► Prism AST
    │  src/compiler/prism.zig
    ▼
Translator ──► Fola AST (arena-allocated tagged unions)
    │  src/compiler/translator.zig, ast.zig
    ▼
Type checker (gradual; annotated code only)
    │  src/compiler/type_checker.zig, type_inference.zig
    ▼
Tree-walking evaluator + conservative mark-and-sweep GC   ◄── used by the REPL, `--profile`, and as the fallback
       src/vm/eval.zig, env.zig, gc_heap.zig, src/vm/*.zig (stdlib)

Fola AST ──► Bytecode compiler ──► Bytecode VM             ◄── default for `fola run`; unsupported code falls back
             src/compiler/compiler.zig   src/vm/vm.zig, instructions.zig
```

| Decision | Rationale |
|----------|-----------|
| Ruby-like syntax | Familiar, expressive, optimized for developer happiness |
| Zig as host | Explicit memory control, cross-compilation, excellent C FFI |
| Prism for parsing | Battle-tested Ruby parser maintained by the Ruby core team |
| Arena allocation for the AST | Parse trees are freed at once, with no per-node tracking |
| Conservative GC | The evaluator keeps values in ordinary Zig locals, so the collector scans the stack like CRuby and Boehm do |
| Optional gradual typing | Type annotations where you want them, inference where you don't |

More detail is in [docs/architecture.md](docs/architecture.md),
[docs/translation-pipeline.md](docs/translation-pipeline.md),
[docs/memory-strategy.md](docs/memory-strategy.md), and
[docs/prism-bindings.md](docs/prism-bindings.md).

---

## Current status

**Working:**

- Prism parsing, AST translation, and tree-walking evaluation of most
  everyday Ruby: classes, modules, blocks, procs, exceptions
  (`begin`/`rescue`/`ensure`/`retry`), pattern matching, destructuring, and
  the full Enumerable family
- Conservative garbage collection
- The standard library, tooling, and toolchain described above
- CI on Ubuntu and macOS. It builds, runs the test suite, runs the REPL
  terminal and package manager integration tests, and checks line coverage
  of `src/vm/` (90% floor)

**In progress or limited:**

- **Bytecode VM.** `fola run` runs a program on the bytecode VM, falling
  back to the tree walker for what the compiler can't handle yet and for
  `--profile`. `--vm` runs on the VM only and reports such a program as an
  error, `--tree-walker` forces the evaluator, and `FOLA_ENGINE` (`vm`,
  `auto`, `tree_walker`) sets the default. The compiler handles
  literals, string interpolation, indexing, operators, locals, globals,
  every control-flow form (including `break`, `next` and `return` in blocks,
  `case`/`when`, `case`/`in`, `for`, `loop do`), method calls, blocks with
  `yield`, `def` with every parameter kind, classes and modules
  (inheritance, `include`, `attr_*`, `super`), constants, class variables,
  `raise` with `begin`/`rescue`/`else`/`ensure`/`retry`, and threads,
  fibers and ractors. Integer, Float, Symbol and `nil`/`true`/`false`
  methods and `puts`/`print`/`p` come from a standard library both engines
  share (`src/vm/builtins/`); the methods of Array, Hash, String, Range and
  Object, `Math`, `Time`, `File`, `JSON`, `ENV`, `ARGV`, `DATA` and the
  rest run through the tree walker's own implementations, which call back
  into the VM for blocks and your methods (`src/vm/vm_bridge.zig`). The
  sandbox options work; `--profile` still uses the tree walker, and
  `redo` and `when *list` don't compile. `zig build test-parity` runs the
  programs in `tests/parity` on both engines and compares them.

  **VM benefits and limits.** Compiled code executes bytecode on a VM stack,
  avoiding the tree walker's repeated AST-node evaluation. This is most
  useful for compute-heavy code with loops, arithmetic and recursive calls.
  In isolated VM-versus-evaluator benchmarks, those workloads have measured
  around 50x faster; this measures execution only, excluding parsing,
  translation and compilation. The separate `bench/*.fola` command-line suite
  compares Fola with Ruby, so its results do not measure the VM's speedup over
  the tree walker. Many common
  methods—especially Array, Hash, String, Range and Object methods—still use
  tree-walker implementations through a VM bridge, so choosing `--vm` alone
  does not make those operations VM-native. See
  [docs/benchmarks.md](docs/benchmarks.md) for what each comparison measures.
- **Translator coverage.** Some Ruby syntax is rejected with
  `unsupported syntax`, notably `class << self`,
  `&blk` parameters other than `&:symbol`, and the `rescue` modifier.
- **Type annotations.** The checker exists, but the source frontend for
  annotation syntax doesn't yet.
- **Ractor** runs only on the tree walker.

Changes are tracked in [CHANGELOG.md](CHANGELOG.md), and open work is in
[GitHub Issues](https://github.com/kamalogudah/fola/issues).

---

## Building

```bash
zig build                          # everything; -Dwasm=false skips the WebAssembly runtimes
zig build -Doptimize=ReleaseFast   # optimized build
zig build -Dtarget=aarch64-macos   # cross-compile
zig build run -- run hello.fola    # build and run (args after -- go to fola)
```

| Step | Builds |
|------|--------|
| `zig build wasm` | `zig-out/bin/fola-wasi.wasm` |
| `zig build web` | `zig-out/bin/fola-web.wasm` |
| `zig build playground` | the web playground in `zig-out/playground` |
| `zig build runtimes` | `folac` runtimes in `zig-out/lib/fola/runtime` (`-Druntime-targets=all` for every target) |

---

## Testing

Tests are inline Zig tests plus a few Python and Node integration scripts in
`tests/`.

```bash
zig build test                 # full suite (includes check-docs)
zig build test --summary all   # with a per-binary summary
```

| Step | Covers |
|------|--------|
| `test-spec` | FolaSpec DSL, matchers, mocking, coverage, CLI |
| `test-repl` | REPL units and CLI |
| `test-thread` | Concurrency |
| `test-exceptions` | Exception handling |
| `test-ffi` | C FFI calls, structs, callbacks, memory |
| `test-extension` | Native extension loading and registration |
| `test-doc` | Documentation extraction and generators |
| `test-i18n` | Internationalization, localization, ICU |
| `test-folagem` | Package format, resolution, lockfile, registry server |
| `test-folagem-registry` | Registry HTTP integration (Python 3) |
| `test-wasi` | Compile to WASI and run on wasmtime or Node |
| `test-web` | Browser runtime, JS interop, playground (Node, headless Chrome if installed) |
| `test-native` | `folac` standalone executables |
| `check-docs` | Every public `src/vm/` declaration and builtin method is documented |
| `coverage` | kcov line coverage of `src/vm/`, failing below 90% (`-Dcoverage-threshold=N`) |

Terminal and package manager checks that CI also runs:

```bash
python3 tests/repl_terminal.py zig-out/bin/fola
python3 tests/folagem_cli.py zig-out/bin/folagem zig-out/bin/fola
```

---

## Benchmarks

`bench/` holds programs that run unchanged under both `fola run` and `ruby`:

```bash
zig build -Doptimize=ReleaseFast
bench/run.sh            # all benchmarks, best of 3
bench/run.sh -y -m      # also Ruby --yjit and peak memory
```

See [bench/README.md](bench/README.md) and [docs/benchmarks.md](docs/benchmarks.md).
`zig build bench` runs the in-process VM-versus-tree-walker benchmarks.

---

## Vendored dependencies

[Prism](https://github.com/ruby/prism) is a git submodule at `vendor/prism`,
pinned to commit `70519ed7` on Prism's `main` branch. Fola uses Prism's arena
allocator API (`pm_arena_new` / `pm_arena_free`), which no stable release
includes yet (`v1.9.0` predates it). Repin to a release tag once one ships
with it.

```bash
git submodule update --init --recursive   # if you cloned without --recurse-submodules
ruby vendor/prism/templates/template.rb   # regenerate after every submodule update
```

The template step generates the C sources Prism doesn't commit (`node.c`,
`diagnostic.c`, `serialize.c`, `include/prism/ast.h`, ...). It needs only Ruby's
stdlib, and CI runs it before `zig build`.

---

## Project layout

```
fola/
├── build.zig, build.zig.zon     # build graph and package manifest
├── src/
│   ├── main.zig                 # `fola` CLI entry point
│   ├── root.zig                 # library root (libfola.a)
│   ├── repl*.zig                # interactive shell
│   ├── spec_cli.zig, doc_cli.zig, build_cli.zig, extension_cli.zig
│   ├── folac_main.zig, native_main.zig, wasm_main.zig   # compiler and runtimes
│   ├── folagem*.zig             # package manager and registry server
│   ├── compiler/                # Prism bindings, AST, translator, type system,
│   │                            # bytecode compiler, disassembler, doc generator
│   └── vm/                      # evaluator, GC, bytecode VM, and the standard library
├── docs/                        # guides; docs/stdlib/ is the library reference
├── tests/                       # Python/Node integration tests and fixtures
├── bench/                       # Fola-vs-Ruby benchmarks
├── examples/                    # native extension example
├── include/fola_ext.h           # C header for native extensions
├── web/                         # browser loader (fola.mjs) and playground
├── deploy/registry/             # folagem-registry deployment (systemd, Caddy, Docker)
├── scripts/                     # install, docs check, coverage report
├── fola_plan.md                 # 48-week roadmap
└── vendor/prism/                # Prism parser submodule
```

---

## Roadmap

Fola follows a 48-week plan in four quarters. The week-by-week breakdown is
in [`fola_plan.md`](fola_plan.md), and progress is on the
[project board](https://github.com/users/kamalogudah/projects/4).

| Quarter | Theme | Milestones |
|---------|-------|------------|
| **Q1** | Core Language | Foundation & Parsing, Interpreter Core, Bytecode VM & Performance |
| **Q2** | Standard Library | Core Stdlib, I/O & System, Advanced Collections & Data |
| **Q3** | Advanced Features & Tooling | Type System & Safety, Developer Tooling, FFI & Native Integration |
| **Q4** | Ecosystem & Production | Web Framework & Networking, Production Readiness, Ecosystem Launch |

Every quarter's work has at least a first implementation. The main open
items are finishing the bytecode VM (`fola run` already uses it by default), the
type-annotation frontend, and wider Ruby syntax coverage in the translator.

---

## Contributing

Contributions are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) for the
full guidelines. In brief:

- Format Zig code with `zig fmt`.
- Prefer specs ported from [ruby/spec](https://github.com/ruby/spec) so behavior matches MRI. Add custom tests under `tests/` only when needed.
- Document every public declaration in `src/vm/` and every builtin method in `docs/stdlib/`. `zig build check-docs` enforces this.
- Keep standard library coverage at or above 90% (`zig build coverage`).
- Make atomic commits with imperative, capitalized subjects wrapped at 72 characters.

Check [GitHub Issues](https://github.com/kamalogudah/fola/issues) for open
tasks, and open an issue first if you're unsure whether a change fits the
project's direction.

---

## License

MIT. See [LICENSE](LICENSE).
