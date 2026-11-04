# WebAssembly (WASI) target

Fola programs compile to standalone WebAssembly modules that run on any
WASI preview 1 host: [wasmtime](https://wasmtime.dev), wasmer, WasmEdge,
Node's built-in `node:wasi`, or a browser WASI shim.

```sh
zig build                      # also installs zig-out/bin/fola-wasi.wasm
zig-out/bin/fola build --target wasm32-wasi -o app.wasm app.fola
wasmtime --dir . app.wasm arg1 arg2
```

No wasmtime? Node 20+ can run the same module:

```sh
node tests/wasi_host.mjs --dir . app.wasm arg1 arg2
```

`tests/wasi_host.mjs` takes wasmtime-style `--dir HOST[::GUEST]` and
`--env NAME=VALUE` flags.

## How a program becomes a module

`zig build` (or just `zig build wasm`) compiles the interpreter itself, along
with Prism, for `wasm32-wasi` into `fola-wasi.wasm` (about 1.8 MB,
ReleaseSmall). Pass `-Dwasm=false` to skip it. `fola build` then bundles your
script into a copy of that runtime. The work is done by
`src/compiler/wasm.zig`, which reads and writes the WebAssembly binary format
directly:

1. The script is checked first: a syntax error, or a construct the
   translator doesn't support yet, fails the build instead of the run.
2. The script goes in as a new **passive data segment**. Instantiation leaves
   passive segments alone, so the script can't collide with the runtime's
   static data or heap.
3. The runtime exports two placeholder functions,
   `fola_payload_size() -> i32` and `fola_payload_copy(dest: i32)`.
   `fola build` emits new bytecode for their bodies (`i32.const <len>`, and
   `memory.init` + `data.drop` on the new segment) and adds the `datacount`
   section that `memory.init` needs. No function, type or segment indices
   move, so the rest of the runtime's code is copied byte for byte.
4. A `fola.bundle` custom section records what was embedded:
   `{"format":1,"script":"app.fola","bytes":123}`.

At startup the runtime asks for the payload. If there is one, it copies the
script into memory it allocated and runs it, and every command-line argument
becomes `ARGV`. A bundled module is self-contained: the script doesn't have to
be readable at run time.

`fola build` options:

| Option | Meaning |
| --- | --- |
| `--target wasm32-wasi` | The only target so far (also accepts `wasm32-wasip1`); it is the default. |
| `-o OUTPUT` | Output path (default: the script's name with `.wasm`). |
| `--runtime PATH` | The runtime to build on. Otherwise `$FOLA_WASM_RUNTIME`, else `fola-wasi.wasm` beside the `fola` executable. |

The bare runtime runs scripts directly as well:

```sh
wasmtime --dir . zig-out/bin/fola-wasi.wasm app.fola args...
wasmtime zig-out/bin/fola-wasi.wasm -e 'puts 6 * 7'
```

## The `WASI` module

```ruby
require 'wasi'

file = WASI::File.open("/tmp/test.txt", "w")
file.puts "Hello from Fola WASM!"
file.close
```

| Call | Returns |
| --- | --- |
| `WASI::File`, `WASI::Dir` | The ordinary `File` and `Dir` classes. In a WASI build their I/O already goes through `path_open`, `fd_read`, `fd_write`, `fd_readdir` and so on. |
| `WASI.wasm?` | `true` inside a WebAssembly module. |
| `WASI.args` | The program's arguments (same as `ARGV`). |
| `WASI.environ`, `WASI.getenv(name)` | The environment the host passed in (`environ_get`); `ENV` works too. |
| `WASI.preopens` | The directories the host granted, as the module sees them (`fd_prestat_dir_name`). |
| `WASI.clock_time(clock = :realtime)` | Nanoseconds on `:realtime`, `:monotonic` or `:process_cputime` (`clock_time_get`). |
| `WASI.random_bytes(n)` | `n` bytes from `random_get`, as a String. |
| `WASI.exit(status = 0)` | Like `exit`: runs `at_exit`/`EXIT` traps, then `proc_exit`. |

Outside WebAssembly, `require 'wasi'` still works and the calls answer from
the host OS: `wasm?` is `false`, `preopens` is empty, and clocks and
randomness come from the kernel. So the same script runs under `fola run`.

## Files and the sandbox

A WASI module only sees the directories the host preopens (`--dir`). The
runtime maps paths onto them the way wasi-libc does for C programs:

* An absolute path goes to the preopen with the longest matching prefix:
  with `--dir ./data::/data`, `/data/x.txt` opens `x.txt` in that
  directory.
* A relative path goes to the working directory's preopen: the one named
  `.`, else the first one.
* With `--dir .`, that directory is also the root. `Dir.pwd` is `/`, and
  `/lib/x.fola` and `File.expand_path("lib")` (which gives `/lib`) both point
  inside it.
* Anything else fails with `Errno::ENOENT`/`EACCES`, and `..` can't climb out
  of a preopen.

`require` and `$LOAD_PATH` work against these paths. WASI has no `realpath`,
so `File.realpath` checks that the path exists and normalizes it lexically
(symlinks are not followed).

## What WASI can't do

These raise Ruby exceptions instead of trapping the module:

| Feature | In a WASI module |
| --- | --- |
| `Thread.new`, `Fiber.new`, `Ractor.new` | `ThreadError`: "can't create Thread: threads are not supported on this platform" (WASI preview 1 has one thread). |
| `Process.fork`, `Process.spawn`, `Process.kill`, `Process.wait` | "Function not implemented on this platform" (`NotImplementedError` for `fork`). `Process.pid` is `1`; uid/gid are `0`. |
| `trap`, `Signal` | There are no signals: `Signal.list` only has `EXIT`, and trapping any other signal raises `ArgumentError`. `trap("EXIT")` works. |
| `FFI`, native extensions | `LoadError`: nothing can be loaded dynamically. |
| `SQLite3` | `SQLite3::Exception`: "libsqlite3 could not be loaded". |
| Sockets, `Net::HTTP`, `Redis` | Connecting fails with "Network is down" (preview 1 has no socket API). `Socket.gethostname` is `"localhost"`. |

The runtime doesn't use the collecting heap (`docs/memory-strategy.md`). The
collector scans the native stack, and WebAssembly keeps locals where it can't
be scanned, so memory used by a script is only freed when the interpreter
frees it itself.

## Tests

```sh
zig build test-wasi    # also part of `zig build test`
```

`tests/wasi_runtime.py` builds modules with `fola build` and runs them on
wasmtime when it's installed (or the host named by `$FOLA_WASI_HOST`), else on
Node through `tests/wasi_host.mjs`. It skips when neither is available. The
binary-format code (LEB128, sections, the bundler) has unit tests in
`src/compiler/wasm.zig`, and the WASI calls in `src/vm/wasi.zig`.
