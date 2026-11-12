# Getting Started with Fola

This guide takes you from an empty machine to a building, testing Fola
checkout. The whole flow takes well under 10 minutes on a typical connection
(measured end-to-end at roughly one minute, most of it spent compiling Prism).

> Just want the commands? The [README](../README.md#getting-started) has a
> condensed quickstart. This document is the full version, with
> platform-specific notes and troubleshooting.

---

## 1. Prerequisites

| Tool | Version | Why it is needed |
|------|---------|------------------|
| [Zig](https://ziglang.org/download/) | `0.16.0` or later | Host language and build system |
| `git` | any recent | Cloning; managing the Prism submodule |
| GNU Readline | system version | Interactive line editing and persistent REPL history |
| [Ruby](https://www.ruby-lang.org/) | any recent | Runs once to generate Prism's template-based C sources |
| C compiler toolchain | — | **Not required separately.** Zig bundles clang and compiles Prism's C99 sources itself (`zig cc`). A system gcc/clang is only useful if you want to inspect or debug the C code outside the Zig build. |

### Installing the prerequisites

**Zig** — download from <https://ziglang.org/download/> or use a package
manager:

```bash
# macOS (Homebrew)
brew install zig

# Linux (Snap)
snap install zig --classic --beta

# Windows (winget)
winget install zig.zig
```

Verify with `zig version` — it must print `0.16.0` or newer. The minimum is
enforced by `build.zig.zon` (`minimum_zig_version`) and CI builds with exactly
`0.16.0`.

**git** — usually preinstalled on macOS/Linux. On Windows, use
[Git for Windows](https://git-scm.com/download/win).

**Readline and libffi** — install `libreadline-dev libffi-dev` on Debian/Ubuntu. On macOS, run
`brew install readline libffi` and set
`export PKG_CONFIG_PATH="$(brew --prefix readline)/lib/pkgconfig:$(brew --prefix libffi)/lib/pkgconfig"` before building.
The interactive shell currently targets POSIX terminals (Linux and macOS).

**Ruby** — usually preinstalled on macOS and most Linux distributions. Any
version works: the template generator only uses stdlib (`erb`/`yaml`). Verify
with `ruby --version`. If you need one, see
<https://www.ruby-lang.org/en/documentation/installation/> — or use the Ruby
that ships with your OS; no gems are required.

---

## 2. Clone and initialize submodules

Fola vendors the [Prism](https://github.com/ruby/prism) parser as a **git
submodule** at `vendor/prism`, so a plain `git clone` is not enough — you must
also fetch the submodule.

**Option A — one step (recommended):**

```bash
git clone --recurse-submodules https://github.com/kamalogudah/fola.git
cd fola
```

**Option B — if you already cloned without `--recurse-submodules`:**

```bash
git submodule update --init --recursive
```

Verify the submodule is populated — `vendor/prism/src/prism.c` should exist:

```bash
ls vendor/prism/src/prism.c
```

> **Note on the pin:** the submodule is pinned to commit `70519ed7` on Prism's
> `main` branch, not a release tag, because Fola uses Prism's arena allocator
> API (`pm_arena_new` / `pm_arena_free`) which has not shipped in any stable
> release yet (`v1.9.0` predates it). See
> [Vendored Dependencies](../README.md#vendored-dependencies) in the README for
> how to repin.

---

## 3. Generate Prism's template-based C sources

Several Prism C sources — `node.c`, `diagnostic.c`, `serialize.c`, `tokens.c`,
`json.c`, `prettyprint.c`, and the `include/prism/ast.h` header — are **not
committed** to the Prism repository. They are generated from ERB templates and
`zig build` will fail with missing-file errors without them.

Generate them once per fresh checkout (and again whenever the submodule pin
changes):

```bash
ruby vendor/prism/templates/template.rb
```

CI runs exactly this command before building (see `.github/workflows/ci.yml`).

---

## 4. Build

```bash
# Debug build (default): zig-out/bin/fola, zig-out/lib/libprism.a, zig-out/lib/libfola.a
zig build

# Run the compiler CLI
zig build run

# Pass arguments to the CLI after `--`
zig build run -- --version
# => Fola compiler (using Prism 1.9.0)

# Run the full test suite
zig build test
```

### Useful variations

```bash
# Optimized release build
zig build -Doptimize=ReleaseFast

# Cross-compile (example: Apple Silicon Mac)
zig build -Dtarget=aarch64-macos

# Verbose test summary
zig build test --summary all
```

### What the build produces

| Artifact | Path | Description |
|----------|------|-------------|
| `fola` CLI | `zig-out/bin/fola` | Command-line front end (`run`, `parse`, `--version`) |
| `libprism.a` | `zig-out/lib/` | Prism's C sources, compiled **once** and shared by all consumers |
| `libfola.a` | `zig-out/lib/` | The Fola compiler/runtime as a static library for native embedding |

---

## 5. Run your first parse test

There are two good "hello, parser" moments — pick either.

### a. Parse a file with the CLI

```bash
echo '42' > hello.fola
zig build run -- parse hello.fola
```

Expected output:

```
--- Fola AST ---
Integer(42)
```

The CLI parses the file with Prism, translates the Prism AST into the Fola
AST, and pretty-prints the result.

> The translator is still partial (milestone 1): literals and simple
> expressions work, but some node kinds — e.g. method calls like
> `puts "hi"` — are not translated correctly yet. Stick to literals
> (`42`, `3.14`, `"hello"`, `:sym`) for now.

### b. Run the parser unit tests directly

The first parse tests live in `src/compiler/prism.zig` (see the
`Tests` section at the bottom of the file). `zig build test` runs everything;
to run just the Prism binding tests, invoke `zig test` on that file, reusing
the `libprism.a` that `zig build` already produced:

```bash
# Requires a prior `zig build` (for zig-out/lib/libprism.a)
zig test src/compiler/prism.zig \
  -I vendor/prism/include \
  -L zig-out/lib -lprism -lc
```

Run a single named test with `--test-filter`:

```bash
zig test src/compiler/prism.zig \
  -I vendor/prism/include \
  -L zig-out/lib -lprism -lc \
  --test-filter "end-to-end: parse and walk '1 + 2'"
```

Expected output:

```
1/1 prism.test.end-to-end: parse and walk '1 + 2'...OK
All 1 tests passed.
```

This test parses `1 + 2` through the full binding surface — arena, parser,
diagnostics, node introspection — and asserts the shape of the resulting AST
(a `PM_CALL_NODE` for `:+` with integer receiver `1` and argument `2`). It is
the reference example for how the binding layer is meant to be used; see
[prism-bindings.md](prism-bindings.md) for a walkthrough.

---

## 6. Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| `error: unable to open 'vendor/prism/src/node.c'` (or `diagnostic.c`, `tokens.c`, ...) | Template-generated Prism sources missing | Run `ruby vendor/prism/templates/template.rb` (step 3) |
| `vendor/prism` directory is empty | Submodule not initialized | Run `git submodule update --init --recursive` (step 2) |
| `zig: error: minimum zig version ...` or syntax errors in `build.zig` | Zig older than 0.16.0 | Upgrade Zig (step 1) |
| `ruby: command not found` | Ruby not installed | Install any recent Ruby (step 1); no gems needed |
| `zig test ... -lprism` fails with `error: unable to find library 'prism'` | `libprism.a` not built yet | Run `zig build` first |
| Tests pass but `fola parse somefile` panics in the translator | Known limitation: the Prism→Fola translator is partial | Expected at this stage; literals work, calls don't yet |

---

## 7. Where to go next

- [architecture.md](architecture.md) — the compiler pipeline and module map
- [prism-bindings.md](prism-bindings.md) — how the Prism C binding layer works
- [`fola_plan.md`](../fola_plan.md) — the 48-week roadmap
- [`CONTRIBUTING.md`](../CONTRIBUTING.md) — commit and testing conventions
