# Fola

[![CI](https://github.com/kamalogudah/fola/actions/workflows/ci.yml/badge.svg)](https://github.com/kamalogudah/fola/actions/workflows/ci.yml)

Fola is a Ruby-like language implemented in [Zig](https://ziglang.org/).
It uses [Prism](https://github.com/ruby/prism) to parse source. You can run
scripts, experiment in a REPL, run FolaSpec tests and bundle a script with
an interpreter for native or WebAssembly targets.

**Ruby compatibility is partial.** Fola has its own runtime, libraries and
package manager. A program that parses as Ruby can still use unsupported
syntax, methods or load paths. See [current status](#current-status) for
engine differences and [the roadmap](Fola_roadmap.md) for open work.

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
zig build                                 # install the default tools into zig-out/
zig build test                            # run the test suite

zig-out/bin/fola --help
zig-out/bin/fola --version                # => Fola 0.0.3 (Prism 1.9.0)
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
| `folac` | Bundles the main script with a prebuilt interpreter (default target `native`) |
| `folagem` | Package manager (init, install, update, search, publish, keygen) |
| `folagem-registry` | Package registry server (see [deploy/registry](deploy/registry/README.md)) |
| `fola-wasi.wasm` | The interpreter built for `wasm32-wasi` |
| `fola-web.wasm` | The interpreter built for the browser |

### `fola` commands

| Command | What it does |
|---------|--------------|
| `fola` | Start the REPL (piped input is evaluated without prompts) |
| `fola run [options] FILE [args]` | Run a program. Options include `--vm`, `--tree-walker`, `-I DIR`, `--profile[=PATH]`, `--sandbox`, `--sandbox-root=DIR`, `--sandbox-writable`, `--allow-net=HOSTS`, `--safe=N` |
| `fola parse FILE` | Print the Fola AST |
| `fola spec [FILES/DIRS]` | Run FolaSpec tests (default `spec/**/*_spec.fola`) |
| `fola spec --mspec [FILES/DIRS]` | Run ruby/spec files (`*_spec.rb`) with the MSpec shim |
| `fola doc [options] FILES` | Generate HTML or Markdown API documentation |
| `fola build [options] FILE` | Same packager as `folac` (default target `wasm32-wasi`) |
| `fola extension build SRC.zig -o LIB.so` | Build a native extension |
| `fola --help` | Show commands and run options |
| `fola --version` | Print the Fola and Prism versions |

`FOLALIB` (colon-separated) adds to `$LOAD_PATH`. Both engines support
`FOLA_GC_STRESS=N`. The tree walker also reads `FOLA_GC=0` to disable
collection and `FOLA_GC_STATS=1` to report statistics on exit.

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

Use `fola run --tree-walker app.fola` with `debugger` or `binding.irb` in
the script to inspect locals at a `(fola)` prompt. Enter `continue` or
`exit` to resume. These prompts are unavailable on the bytecode VM.

### Testing with FolaSpec

Save this as `spec/array_spec.fola` and run `fola spec`.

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

A dated snapshot of results is in
[ruby_spec_status.md](ruby_spec_status.md). For the runner, see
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

Set `FOLAGEM_REGISTRY` to use a registry. Pass installed library directories
to `fola run` with `-I` or `FOLALIB`. Version constraints such as `~> 1.0` and `>= 2.0` work with local stores and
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
    "User " + id
  end
end

p Fola::Web.call(app, Fola::Web.env_for("/users/7"))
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

`fola run` invokes a checker on the translated AST. The CLI cannot yet
attach type annotations from source. The [type system guide](docs/type-system.md)
describes the proposed syntax and the checks available on annotated ASTs.

### Profiling

```ruby
require 'profile'

Profile.start
# ... code to profile ...
Profile.stop
Profile.print_report
```

`fola run --profile=profile.html app.fola` uses the tree walker and writes an HTML report with
hotspots, a flame graph, and allocation tables. `--profile=app.folded` writes
collapsed stacks for `flamegraph.pl`. See [docs/profiling.md](docs/profiling.md).

### Logging and observability

```ruby
require 'fola/logger'

logger = Fola::Logger.new("myapp")
logger.info "Starting up", version: "1.0.0"
Fola::Telemetry.tracer("myapp").in_span("boot") { logger.info "traced" }
Fola::Metrics.counter(:boots_total).increment
Fola::Health.check(:app) { true }
```

Structured JSON logs, OpenTelemetry tracing, Prometheus metrics, and health
checks. See [docs/observability.md](docs/observability.md).

### Runtime restrictions

The sandbox checks operations inside the runtime. Review its
[limits](docs/security.md#how-it-is-enforced) before relying on it.

```sh
fola run --sandbox untrusted.fola
fola run --sandbox-root=./data --sandbox-writable --allow-net=localhost untrusted.fola
```

The following example assumes `jail/input.txt` exists. The final call
demonstrates a denied operation.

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
puts Fola::Crypto::SHA256.hexdigest("hello")
puts Random::Secure.uuid
```

See [docs/crypto.md](docs/crypto.md).

### Internationalization

```ruby
require 'fola/i18n'

puts I18n.format_currency(1234.5, locale: :de)
```

See [docs/i18n.md](docs/i18n.md).

### Concurrency

Both engines implement threads, mutexes, queues, fibers and experimental
actors. Threads take turns executing Fola code under a global interpreter
lock. Threaded programs can differ between engines, and actor operations
can crash the VM. See [concurrency](docs/concurrency.md) and the
[open failures](Fola_roadmap.md#execution-and-loading).

```ruby
worker = Thread.new { 21 * 2 }
puts worker.value # 42
```

### C FFI and native extensions

`FFI::Library` and `FFI::Struct` bind C functions, structs, and callbacks
through libffi ([docs/ffi.md](docs/ffi.md)). `fola extension build` builds Zig
extensions. C extensions use the public ABI and a separate C build step
([docs/native_extensions.md](docs/native_extensions.md),
[examples/native_math.zig](examples/native_math.zig), [include/fola_ext.h](include/fola_ext.h)).

### Standalone executables

```bash
zig build runtimes                  # build native runtimes for this host
zig-out/bin/folac --release -o hello hello.fola
./hello
```

`folac` appends the main script's source to a prebuilt interpreter. The
executable runs without a Fola installation. Additional source files must
still be available at runtime. Linux and macOS targets are available for
x86_64 and aarch64 with matching runtimes. See [packaging and runtime
limits](docs/compilation.md) for cross-target builds, static linking and FFI.

### WebAssembly

```bash
fola build --target wasm32-wasi -o app.wasm app.fola
wasmtime --dir . app.wasm

fola build --target web -o site/app.html app.fola
python3 -m http.server -d site
```

The WASI and browser builds embed the main script in a WebAssembly
interpreter. WASI programs can use `require 'wasi'`. Browser programs can
use `require 'js'` to access JavaScript and the DOM. `zig build playground`
installs the browser playground in `zig-out/playground`. See
[WebAssembly](docs/webassembly.md) for host requirements and limits.

---

## Standard library

The [standard library reference](docs/stdlib/README.md) describes the
runtime APIs. Some need external libraries or services such as SQLite
or Redis. A built-in constant can exist without a matching `require` path.

| Area | Highlights |
|------|-----------|
| Core | `Kernel`, `Object`, `Integer` (arbitrary precision), `Float`, `Rational`, `Complex`, `String`, `Symbol`, `Array`, `Hash`, `Range`, `Enumerator` (incl. `lazy`), `Regexp` (named captures and lookaround), exceptions, `case`/`in` pattern matching |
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
Type checker (source annotations unavailable)
    │  src/compiler/type_checker.zig, type_inference.zig
    ▼
Tree-walking evaluator + conservative mark-and-sweep GC   ◄── used by the REPL, `--profile`, and as the fallback
       src/vm/eval.zig, env.zig, gc_heap.zig, src/vm/*.zig (stdlib)

Fola AST ──► Bytecode compiler ──► Bytecode VM             ◄── default for `fola run`; compilation failure triggers fallback in auto mode
             src/compiler/compiler.zig   src/vm/vm.zig, instructions.zig
```

| Decision | Rationale |
|----------|-----------|
| Ruby-like syntax | Familiar, expressive, optimized for developer happiness |
| Zig as host | Explicit memory control, cross-compilation, excellent C FFI |
| Prism for parsing | Battle-tested Ruby parser maintained by the Ruby core team |
| Arena allocation for the AST | Parse trees are freed at once, with no per-node tracking |
| Conservative GC | The evaluator keeps values in ordinary Zig locals, so the collector scans the stack like CRuby and Boehm do |

More detail is in [docs/architecture.md](docs/architecture.md),
[docs/translation-pipeline.md](docs/translation-pipeline.md),
[docs/memory-strategy.md](docs/memory-strategy.md), and
[docs/prism-bindings.md](docs/prism-bindings.md).

---

## Current status

### Choosing an engine

| Command | Execution |
|---|---|
| `fola run FILE` | Auto mode tries bytecode first. If compilation fails, it runs the whole program on the tree walker. Source containing `folaspec` (case-insensitive) goes directly to the tree walker. |
| `fola run --vm FILE` | Reports bytecode compilation failures. Many built-in methods still call the evaluator through the [VM bridge](src/vm/vm_bridge.zig). |
| `fola run --tree-walker FILE` | Evaluates the AST directly. Use this for interactive debugging. |
| `fola run --profile FILE` | Profiles the tree walker, even when combined with `--vm`. |

`FOLA_ENGINE` sets the default to `auto`, `vm` or `tree_walker`. An explicit
engine flag overrides that setting. Runtime exceptions do not trigger a retry.

### Compatibility limits

- Both engines handle classes, blocks, exceptions, interpolation, simple
  `class << self` definitions, rescue modifiers and loop `redo`. Block
  `redo`, `when *list` and forwarding a named block with `each(&blk)` can
  require the tree walker.
- Check stderr for translation diagnostics. An unsupported statement can
  become a placeholder and the VM can still exit successfully.
- Use `CSV.parse`, `YAML.parse` and `INI.parse` directly. The corresponding
  lowercase names are absent from the [built-in loader](src/vm/loading.zig).
  `require "securerandom"` is recognized, but the API is `Random::Secure`.
- JSON objects use symbol keys by default. Pass `symbolize_names: false`
  for string keys. Marshal uses a Fola-specific binary format.
- Strings use byte indexing. `s << "x"` leaves `s` unchanged. Reassign with
  `s += "x"`. See [String](docs/stdlib/string.md).

`zig build test-parity` compares selected programs on both engines.
[ruby/spec results](ruby_spec_status.md) are historical. See the
[changelog](CHANGELOG.md) for versioned changes.

---

## Building

```bash
zig build                          # default tools; -Dwasm=false skips the WebAssembly runtimes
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

See [known test failures](Fola_roadmap.md#execution-and-loading) for the
current baseline.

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
| `check-docs` | Doc comments and reference entries for tracked runtime declarations and methods |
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
pinned to commit `70519ed7`. The bindings use its arena allocator API
(`pm_arena_new` / `pm_arena_free`).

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
│   ├── folac_main.zig, native_main.zig, wasm_main.zig   # packager and runtimes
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
├── Fola_roadmap.md              # open work and acceptance checks
└── vendor/prism/                # Prism parser submodule
```

---

## Roadmap

[Fola_roadmap.md](Fola_roadmap.md) tracks remaining work, performance
experiments, compatibility tests and release criteria.

---

## Contributing

Contributions are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) for the
full guidelines. In brief:

- Format Zig code with `zig fmt`.
- Prefer specs ported from [ruby/spec](https://github.com/ruby/spec) so behavior matches MRI. Add custom tests under `tests/` only when needed.
- Document public declarations in `src/vm/` and builtin methods in `docs/stdlib/`. Run `zig build check-docs` to check the tracked names.
- Keep standard library coverage at or above 90% (`zig build coverage`).
- Make atomic commits with imperative, capitalized subjects wrapped at 72 characters.

Check [GitHub Issues](https://github.com/kamalogudah/fola/issues) for open
tasks, and open an issue first if you're unsure whether a change fits the
project's direction.

---

## License

MIT. See [LICENSE](LICENSE).
