# Compilation and distribution

`folac` compiles a Fola program into a single standalone executable that
runs without Fola installed:

```bash
folac --target x86_64-linux --release --static -o myapp myapp.fola
folac --target aarch64-macos --release -o myapp-mac myapp.fola
folac --target wasm32-wasi -o myapp.wasm myapp.fola
```

`folac` is the same command as `fola build`. The difference is the default
target: `folac` builds for the machine it runs on (`native`), and `fola build`
builds for `wasm32-wasi`. WebAssembly modules are covered in
[WebAssembly target](webassembly.md).

## How it works

A native executable is a prebuilt **runtime** with the program appended:

```
[fola-runtime for the target][payload: script name + source][length: u64][FOLAEXE\x01]
```

The runtime (`src/native_main.zig`) is the interpreter without the developer
tools (REPL, `build`, `doc`, `spec`). At startup it reads the end of its own
file. If it finds the trailer, it runs the embedded program and passes every
command-line argument to `ARGV`. A bare runtime also runs
`fola-runtime script.fola` and `fola-runtime -e CODE`, like `fola run`.

Program loaders ignore bytes past the end of the executable image, so
appending the program doesn't disturb the runtime. Because runtimes are
prebuilt for each target, compiling a program is a file copy plus an append.
It's fast, and cross-compiling needs no C toolchain, SDK or Zig.

`folac` checks the script before building, and a syntax error (or a construct
the translator doesn't support yet) fails the build instead of the program.

## Targets

| `--target`                         | Result                                               |
|------------------------------------|------------------------------------------------------|
| `native` (default)                 | This machine                                         |
| `x86_64-linux`, `aarch64-linux`    | ELF; links glibc dynamically, or nothing with `--static` |
| `x86_64-macos`, `aarch64-macos`    | Mach-O; links only libSystem                         |
| `wasm32-wasi`, `web`               | WebAssembly ([details](webassembly.md))              |

Full Zig triples work too. `x86_64-linux-musl` is the same as `x86_64-linux
--static`.

## Options

- `--static`: link statically. On Linux this picks the musl runtime, which is
  a fully static executable with no dynamic loader and no libc. It runs on any
  Linux kernel of that CPU, whatever the distribution. macOS doesn't support
  static executables (every program links libSystem), so `--static` is an
  error there. WebAssembly modules are self-contained anyway.
- `--release`: build on the release runtime (ReleaseFast, symbols stripped)
  instead of the debug runtime (Debug, with symbols and safety checks for
  readable stack traces). A release executable is a few megabytes; a debug
  one is around 90 MB.
- `--upx`: compress the executable with [UPX](https://upx.github.io).
  `$FOLA_UPX` names the binary to run; otherwise `upx` is taken from `PATH`.
  folac compresses the bare runtime first (`upx --best`) and then appends the
  program, so the trailer stays the file's last bytes, outside what UPX
  rewrites. This works for Linux targets only, because UPX doesn't support
  current macOS.
- `-o OUTPUT`: where to write the executable. The default is the script's
  path without its extension (`app.fola` → `app`), or `app.out` for a script
  without an extension. An existing output is replaced, not rewritten, so a
  running copy of it isn't disturbed.
- `--runtime PATH`: build on a specific runtime file.

## Runtimes

folac looks for runtimes in this order:

1. `--runtime PATH`
2. `$FOLA_RUNTIME_DIR/TRIPLE/fola-runtime[-debug]`
3. `PREFIX/lib/fola/runtime/TRIPLE/fola-runtime[-debug]`, where `PREFIX` is
   the directory above folac's `bin`

`zig build` installs this machine's debug runtimes (both glibc and musl on
Linux), because they compile quickly. Release runtimes and other targets
come from the `runtimes` step:

```bash
zig build runtimes                              # this machine, release + debug
zig build runtimes -Druntime-targets=all        # every target folac knows
zig build runtimes -Druntime-targets=aarch64-macos,x86_64-linux-musl
```

`-Druntimes=false` skips the debug runtimes in a plain `zig build`. A
release runtime takes a few minutes to compile, but each one is built once and
reused for every program.

## Limits

- **FFI**: runtimes don't link libffi, which is what lets them depend on
  nothing but libc. `FFI` calls raise in a compiled program. Native extensions
  and SQLite load through `dlopen`, so they work on glibc and macOS but not in
  a `--static` (musl) executable.
- **One file**: the payload is the main script only. `require_relative` and
  `load` of the program's own files read them from disk at run time, as
  `fola run` does. The standard library is built into the runtime, so
  `require 'json'` and the like need nothing on disk.
  `DATA` (the text after `__END__`) is embedded with the script.
- **macOS code signing**: Apple Silicon runs only signed code. The runtime
  carries the ad-hoc signature Zig's linker gives it, and the appended program
  lies past the end of the signed range. This should run locally, but it
  hasn't been verified on a Mac yet. `codesign` refuses to re-sign a file
  with trailing data, so distributing through Gatekeeper (signing and
  notarizing) would need the payload in its own Mach-O segment, which is
  future work.

## Installing Fola

`scripts/install.sh` installs `fola`, `folac`, `folagem`, the WebAssembly
runtimes and the native runtimes into a prefix, using the layout folac
expects:

```bash
scripts/install.sh                       # builds (ReleaseFast) if needed, installs to ~/.local
scripts/install.sh --prefix /usr/local   # system-wide
scripts/install.sh --from zig-out        # install an existing build or an unpacked release
scripts/install.sh --uninstall           # remove what it installed
```

When it builds, `FOLA_RUNTIME_TARGETS` (default `native`) chooses which
targets' runtimes to include. Use `all` for a prefix that cross-compiles
everywhere. The installer records what it copies in
`PREFIX/lib/fola/install-manifest`, and `--uninstall` removes only those
files.

## Tests

`zig build test-native` builds this machine's release runtimes and runs
`tests/native_build.py`. The tests compile programs with folac and check:

- `--static` output has no dynamic loader
- release output has no symbols
- an executable runs from an empty environment in a directory with nothing
  else in it
- `ARGV`, `$0`, `ENV`, exit statuses, exceptions, the `EXIT` trap, `DATA` and
  the collector behave as under `fola run`
- UPX works (with a stand-in, and with the real UPX when it's installed)
- the error messages
- the installer round trip

Other targets' runtimes are checked when present: the executable format and
CPU type, and the program runs under QEMU user emulation when it's available.
# Ahead-of-time native builds

`fola build --aot` compiles the supported numeric subset directly to a native
executable with Zig. Zig is needed when building; the resulting executable
does not need Fola or Zig installed:

```sh
printf 'puts "Hello, world!"\n' > hello.fola
fola build --aot hello.fola -o hello
./hello

cat > sum.fola <<'FOLA'
total = 0
i = 1
while i <= 10
  total = total + i
  i = i + 1
end
puts total
FOLA
fola build --aot sum.fola -o sum
./sum # 55
```

The MVP supports integer literals and arithmetic (`+`, `-`, `*`, `/`, `%`),
local integer variables, integer comparisons, `if`/`else`, `while`, and
`puts`/`print` of integer expressions or string literals. Other syntax fails
with a source-located AOT diagnostic. Integer operations currently use the
target Zig integer semantics; programs whose arithmetic overflows the signed
64-bit range are outside this MVP's parity guarantee.
