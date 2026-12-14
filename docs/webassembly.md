# WebAssembly target

`fola build` embeds the main script in the WebAssembly build of the
Fola interpreter. The default target uses WASI preview 1. Use a compatible
host such as wasmtime or Node. The separate `--target web` build uses a
browser loader and can access JavaScript and the DOM
(see [In the browser](#in-the-browser)).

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
| `--target wasm32-wasi` | The default (also `wasm32-wasip1`). `--target web` (or `wasm32-web`) builds for browsers instead; see [In the browser](#in-the-browser). |
| `-o OUTPUT` | Output path (default: the script's name with `.wasm`). Missing directories are created. |
| `--runtime PATH` | The runtime to build on. Otherwise `$FOLA_WASM_RUNTIME` (`$FOLA_WEB_RUNTIME` for the web), else `fola-wasi.wasm` (`fola-web.wasm`) beside the `fola` executable. |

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

## In the browser

The browser runtime, `fola-web.wasm`, is the same interpreter with one more
module, `JS`, which reaches the page's JavaScript and DOM. `zig build`
installs it next to `fola-wasi.wasm` (`zig build web` builds just that).
`fola build --target web` bundles a script into it:

```sh
zig-out/bin/fola build --target web -o site/app.html app.fola
python3 -m http.server -d site     # then open http://localhost:8000/app.html
```

That writes `site/app.wasm`, the loader `site/fola.mjs`, and, because the
output ends in `.html`, a page that runs the module: its output goes to
`<pre id="output">` and `<main id="app">` is free for the program to fill.
With `-o app.wasm` you get the module and the loader only; load it from your
own page:

```html
<script type="module">
  import { run } from './fola.mjs';
  await run('app.wasm', {
    args: ['--verbose'],
    stdout: (text) => console.log(text),
    stderr: (text) => console.error(text),
  });
</script>
```

`run(source, options)` takes a URL, a `Response`, bytes or a compiled
`WebAssembly.Module`, and resolves with `{ exitCode, instance }`. Pass
`code: '...'` to run source on the bare `fola-web.wasm` (as `-e` does), and
`env: {...}` for `ENV`. `compile(source)` compiles once for many runs. The
loader works in Node too.

`fola.mjs` is a small WASI preview 1 host: arguments, environment, clocks,
randomness, and stdout/stderr go to your callbacks. Stdin is empty, and there
is no filesystem (opening a file raises `Errno::ENOENT`). `sleep` spins,
because a page can't block. Programs run on the page's main thread, so they
can touch the DOM, but a long loop freezes the page until it ends.

The program's state outlives it. When the script finishes, the event
listeners and timers it registered keep calling its blocks, and their output
still reaches `stdout`. The runtime ends with `proc_exit` without returning
from `main`, and the loader implements `proc_exit` by throwing, so nothing
is freed.

### The `JS` module

```ruby
require 'js'

document = JS.document
button = document.createElement("button")
button.textContent = "Click me"
button.addEventListener("click") do |event|
  puts "clicked " + event.type
end
document.body.appendChild(button)
```

| Call | Does |
| --- | --- |
| `JS.global`, `JS.window` | JavaScript's `globalThis`, as a `JS::Object`. |
| `JS.document` | `globalThis.document`. |
| `JS.eval(source)` | Evaluates JavaScript in the global scope. |
| `JS.function { \|args\| ... }` | A JavaScript function that runs the block. Keep it to pass the same function again, e.g. to `removeEventListener`. |
| `JS.undefined`, `JS.null` | Those values, to pass where `nil` (`null`) won't do. |
| `JS.available?` | `true` in the browser runtime. |

A `JS::Object` stands for a JavaScript value. Calling a method it doesn't
define reaches the JavaScript object:

| Fola | JavaScript |
| --- | --- |
| `el.textContent` | `el.textContent` (a property is read) |
| `el.focus`, `el.setAttribute("id", "x")` | `el.focus()`, `el.setAttribute("id", "x")` (a function property is called) |
| `el.hidden = true` | `el.hidden = true` |
| `list.forEach { \|x\| ... }` | `list.forEach((x) => ...)` (a block is passed as the last argument) |
| `obj[:key]`, `obj["key"]`, `arr[0]`, `obj[:key] = v` | Property access by name or index. |
| `obj.call(:name, *args)` | `obj.name(...args)`, for names Fola keeps (below). |
| `fn.apply(*args)` | `fn(...args)` |
| `JS.global[:Date].new(0)` | `new Date(0)` |
| `obj.typeof`, `obj.instanceof?(ctor)` | `typeof obj`, `obj instanceof ctor` |
| `obj.to_s`, `to_i`, `to_f`, `to_a` | `String(obj)`, `Number(obj)`, `Array.from(obj)` (converted) |
| `obj.each { \|x\| ... }` | Iterates `Array.from(obj)`. |
| `obj == other` | `obj === other` |

`class`, `is_a?`, `nil?`, `respond_to?`, `send`, `tap`, `then`, `dup`,
`freeze`, `method`, `object_id` and the other `Object` methods keep their
Fola meaning. Reach JavaScript properties with those names through `[]` or
`call`, e.g. `promise.call(:then) { |v| ... }`.

Values convert at the boundary:

| JavaScript | Fola |
| --- | --- |
| `undefined`, `null` | `nil` (Fola's `nil` becomes `null`) |
| booleans, strings | `true`/`false`, `String` (symbols become strings on the way in) |
| numbers | `Integer` when integral and within ±2^53, else `Float` |
| anything else (objects, arrays, functions, symbols, BigInts) | `JS::Object` |
| array, plain object, function | from a Fola `Array`, `Hash` (keys become strings) or block, recursively |

Other Fola objects don't convert: passing one raises `TypeError`.

A JavaScript exception raises `JS::Error` (a `StandardError`) with the
exception's `String()` as the message. A Fola exception raised in a block
that JavaScript called propagates back through the JavaScript frames to
the Fola code that called them. If that Fola code was itself called from
the event loop, as in a listener or a timer, the error is printed to stderr
the way an uncaught exception is, and the page carries on.

Outside the browser runtime (`fola run`, `fola-wasi.wasm`), `require 'js'`
works, `JS.available?` is `false`, and the other calls raise
`NotImplementedError`. The WASI runtime imports nothing but WASI, so it
still runs on wasmtime and other plain hosts.

Under the hood, JavaScript values stay in a handle table in `fola.mjs`, and
the module holds only their integer handles. The bridge is the `fola_js`
import namespace (`src/vm/js.zig`) plus the `fola_js_callback` export, which
JavaScript calls to run a Fola block.

## Playground

`web/playground/` is an in-browser playground. It has an editor with Fola
highlighting, line numbers and auto-indent, the program's output, and a page
area (`#app`) that programs can draw into. It comes with examples for DOM
events, a todo list, canvas drawing and timers. Ctrl+Enter runs the program,
and Share puts the program in the URL.

```sh
zig build playground                          # assembles zig-out/playground
python3 -m http.server -d zig-out/playground  # then open http://localhost:8000
```

Each run instantiates a fresh copy of `fola-web.wasm` (compiled once) with
`-e SOURCE`. Starting a new run clears the page area and cancels the timers
the last program started.

## Tests

```sh
zig build test-wasi    # also part of `zig build test`
zig build test-web     # also part of `zig build test`
```

`tests/web_runtime.mjs` (run through `tests/web_runtime.py`) tests the `JS`
module and `fola build --target web` on Node. When Chrome or Chromium is
installed (`$CHROME_BIN` picks one), it also drives a headless browser over
the DevTools protocol to test DOM interop, event listeners, timers, canvas,
a page `fola build` made, and the playground. It skips when Node 22+ is
missing.

`tests/wasi_runtime.py` builds modules with `fola build` and runs them on
wasmtime when it's installed (or the host named by `$FOLA_WASI_HOST`), else on
Node through `tests/wasi_host.mjs`. It skips when neither is available. The
binary-format code (LEB128, sections, the bundler) has unit tests in
`src/compiler/wasm.zig`, and the WASI calls in `src/vm/wasi.zig`.
