"""WASI runtime tests: compile Fola programs with `fola build --target
wasm32-wasi` and run them, and the bare runtime, on a real WASI host.

    python3 tests/wasi_runtime.py FOLA FOLA_WASI_WASM

The host is wasmtime when it's on PATH (or named by $FOLA_WASI_HOST), else
Node's `node:wasi` through tests/wasi_host.mjs, which takes the same flags.
With neither, the tests are skipped.
"""
from pathlib import Path
import json
import os
import shutil
import subprocess
import sys
import tempfile

fola, runtime = [str(Path(p).resolve()) for p in sys.argv[1:3]]
here = Path(__file__).resolve().parent


def find_host():
    choice = os.environ.get("FOLA_WASI_HOST")
    if choice and choice != "node":
        return [choice, "run"]
    if not choice and shutil.which("wasmtime"):
        return ["wasmtime", "run"]
    if shutil.which("node"):
        return ["node", "--no-warnings", str(here / "wasi_host.mjs")]
    return None


# `fola build` looks for the runtime beside its executable; the build graph
# hands us artifacts from separate cache directories, so point it there.
# (One check below covers the default lookup.)
os.environ["FOLA_WASM_RUNTIME"] = runtime

host = find_host()
if host is None:
    print("SKIP: no WASI host (install wasmtime or Node.js >= 20)")
    sys.exit(0)


def run(argv, cwd=None, code=0, stdin=None):
    result = subprocess.run([str(a) for a in argv], cwd=cwd, capture_output=True, text=True, input=stdin)
    assert result.returncode == code, (argv, result.returncode, result.stdout, result.stderr)
    return result


def wasi(module, *args, dirs=(), env=(), code=0, cwd=None):
    flags = []
    for d in dirs:
        flags += ["--dir", d]
    for e in env:
        flags += ["--env", e]
    return run([*host, *flags, module, *args], cwd=cwd, code=code)


def build(script, output, *extra, code=0, env=None):
    result = subprocess.run([fola, "build", "--target", "wasm32-wasi", "-o", str(output), *extra, str(script)],
                            capture_output=True, text=True, env=env)
    assert result.returncode == code, (result.returncode, result.stdout, result.stderr)
    return result


def uleb(data, pos):
    """Decode an unsigned LEB128 at `pos`: (value, position after it)."""
    result = shift = 0
    while True:
        b = data[pos]
        pos += 1
        result |= (b & 0x7f) << shift
        shift += 7
        if b < 0x80:
            return result, pos


def custom_section(data, wanted):
    """The body of custom section `wanted` in a module, after its name."""
    pos = 8
    while pos < len(data):
        sid = data[pos]
        size, pos = uleb(data, pos + 1)
        body = data[pos:pos + size]
        pos += size
        if sid == 0:
            name_len, start = uleb(body, 0)
            if body[start:start + name_len] == wanted.encode():
                return body[start + name_len:]
    return None


checks = 0


def check(name):
    global checks
    checks += 1
    print(f"ok {checks} - {name}")


with tempfile.TemporaryDirectory(prefix="fola wasi ") as temp:
    root = Path(temp)
    sandbox = root / "sandbox"
    (sandbox / "lib").mkdir(parents=True)

    # --- The bare runtime ---------------------------------------------------
    assert wasi(runtime, "-e", "puts 6 * 7").stdout == "42\n"
    check("bare runtime evaluates -e")

    result = wasi(runtime, code=2)
    assert "usage: fola-wasi.wasm" in result.stderr
    check("bare runtime without arguments prints usage")

    (sandbox / "args.fola").write_text("puts ARGV.length\nARGV.each { |a| puts a }\n")
    out = wasi(runtime, "/work/args.fola", "one", "two words", dirs=[f"{sandbox}::/work"]).stdout
    assert out == "2\none\ntwo words\n", out
    check("bare runtime runs a script from a preopened directory with ARGV")

    result = wasi(runtime, "/nowhere/missing.fola", code=1)
    assert "can't read '/nowhere/missing.fola'" in result.stderr, result.stderr
    check("bare runtime reports an unreadable script")

    # --- fola build ---------------------------------------------------------
    # The plan's WASI example, plus the environment and clocks.
    app = sandbox / "app.fola"
    app.write_text("""require 'wasi'

file = WASI::File.open("/work/out.txt", "w")
file.puts "Hello from Fola WASM!"
file.close

puts File.read("/work/out.txt")
puts WASI.wasm?
puts WASI.preopens.join(",")
puts WASI.args.join(" ")
puts WASI.getenv("GREETING")
puts ENV["GREETING"]
puts WASI.environ["GREETING"]
puts WASI.getenv("MISSING").nil?
puts WASI.clock_time(:monotonic) > 0
puts WASI.clock_time / 1000000000 > 1577836800
puts WASI.random_bytes(32).bytesize
puts WASI::Dir.exist?("/work")
""")
    module = root / "app.wasm"
    result = build(app, module)
    assert "Built" in result.stdout and module.exists(), result.stdout
    data = module.read_bytes()
    assert data[:8] == b"\0asm\x01\0\0\0"
    info = json.loads(custom_section(data, "fola.bundle"))
    assert info == {"format": 1, "script": "app.fola", "bytes": len(app.read_bytes())}, info
    check("fola build writes a WebAssembly module with fola.bundle metadata")

    out = wasi(module, "alpha", "beta", dirs=[f"{sandbox}::/work"], env=["GREETING=hi"]).stdout
    assert out.splitlines() == [
        "Hello from Fola WASM!", "", "true", "/work", "alpha beta", "hi", "hi", "hi",
        "true", "true", "true", "32", "true",
    ], out
    assert (sandbox / "out.txt").read_text() == "Hello from Fola WASM!\n"
    check("compiled module: WASI::File, args, environment, clocks, random, preopens")

    # The same script runs natively, where WASI answers from the host OS.
    native = sandbox / "native.fola"
    native.write_text(app.read_text().replace("/work", str(sandbox)))
    out = run([fola, "run", native, "alpha"], code=0).stdout.splitlines()
    assert out[0] == "Hello from Fola WASM!" and out[2] == "false" and out[3] == "" and out[4] == "alpha", out
    check("WASI module scripts also run under fola run")

    # The default output name, and the module ignoring the runtime's own
    # script argument (everything is ARGV).
    hello = sandbox / "hello.fola"
    hello.write_text("puts 'hello ' + ARGV.join(',')\n")
    build(hello, sandbox / "hello.wasm")
    run([fola, "build", hello], code=0)
    assert (sandbox / "hello.wasm").exists()
    assert wasi(sandbox / "hello.wasm", "x.fola", "y").stdout == "hello x.fola,y\n"
    check("compiled module passes every argument to ARGV; default output name")

    # --- Filesystem sandboxing ----------------------------------------------
    (sandbox / "lib" / "helper.fola").write_text("def helper\n  'helped'\nend\n")
    fs = sandbox / "fs.fola"
    fs.write_text("""require './lib/helper'
puts helper
puts require('./lib/helper')
puts Dir.pwd
puts File.expand_path("lib")
Dir.mkdir("made")
File.write("made/a.txt", "abc")
puts File.size("/made/a.txt")
puts Dir.children(".").sort.join(",")
File.rename("made/a.txt", "made/b.txt")
puts File.exist?("made/a.txt")
puts File.read("made/b.txt")
File.delete("made/b.txt")
Dir.rmdir("made")
begin
  File.read("../outside.txt")
  puts "escaped"
rescue => e
  puts "sandboxed"
end
""")
    (root / "outside.txt").write_text("secret")
    build(fs, root / "fs.wasm")
    out = wasi(root / "fs.wasm", dirs=[f"{sandbox}::."], cwd=sandbox).stdout
    assert out.splitlines() == [
        "helped", "false", "/", "/lib", "3",
        "app.fola,args.fola,fs.fola,hello.fola,hello.wasm,lib,made,native.fola,out.txt",
        "false", "abc", "sandboxed",
    ], out
    assert not (sandbox / "made").exists()
    check("files, directories and require resolve inside a '.' preopen, which is the root")

    # --- What WASI can't do -------------------------------------------------
    limits = sandbox / "limits.fola"
    limits.write_text("""begin
  Thread.new { 1 }.join
rescue ThreadError => e
  puts e.message
end
begin
  Process.fork { exit 0 }
rescue NotImplementedError => e
  puts e.message
end
puts Process.pid
begin
  require 'ffi'
  module LibC
    extend FFI::Library
    ffi_lib 'c'
  end
rescue LoadError => e
  puts "ffi: LoadError"
end
""")
    build(limits, root / "limits.wasm")
    out = wasi(root / "limits.wasm").stdout
    assert out.splitlines() == [
        "can't create Thread: threads are not supported on this platform",
        "Function not implemented on this platform - fork(2)",
        "1",
        "ffi: LoadError",
    ], out
    check("threads, fork and FFI fail with Ruby exceptions, not traps")

    # --- Exit status and errors ---------------------------------------------
    status = sandbox / "status.fola"
    status.write_text("puts 'bye'\nWASI.exit(7)\n")
    build(status, root / "status.wasm")
    assert wasi(root / "status.wasm", code=7).stdout == "bye\n"
    status.write_text("puts 'before'\nexit 3\n")
    build(status, root / "status.wasm")
    assert wasi(root / "status.wasm", code=3).stdout == "before\n"
    status.write_text("puts 'before'\nraise ArgumentError, 'boom'\n")
    build(status, root / "status.wasm")
    result = wasi(root / "status.wasm", code=1)
    assert result.stdout == "before\n" and "status.fola: boom" in result.stderr, (result.stdout, result.stderr)
    check("exit codes and uncaught exceptions")

    # --- Build failures -----------------------------------------------------
    bad = sandbox / "bad.fola"
    bad.write_text("def broken(\n")
    result = build(bad, root / "bad.wasm", code=1)
    assert "bad.fola:" in result.stderr and not (root / "bad.wasm").exists(), result.stderr
    check("fola build rejects a syntax error")

    result = build(hello, root / "x.wasm", "--target", "riscv64-plan9", code=1)
    assert "unsupported target 'riscv64-plan9'" in result.stderr, result.stderr
    result = build(hello, root / "x.wasm", "--runtime", str(root / "missing.wasm"), code=1)
    assert "can't read the WASI runtime" in result.stderr, result.stderr
    result = build(hello, root / "x.wasm", "--runtime", str(sandbox / "hello.wasm"), code=1)
    assert "already contains a program" in result.stderr, result.stderr
    (root / "junk.wasm").write_bytes(b"not wasm")
    result = build(hello, root / "x.wasm", "--runtime", str(root / "junk.wasm"), code=1)
    assert "not a valid WebAssembly module" in result.stderr, result.stderr
    result = build(hello, root / "x.wasm", code=1,
                   env={**os.environ, "FOLA_WASM_RUNTIME": str(root / "missing.wasm")})
    assert "missing.wasm" in result.stderr, result.stderr
    check("fola build reports bad targets and runtimes")

    # Without --runtime or $FOLA_WASM_RUNTIME, the runtime installed beside
    # the fola executable is used.
    install = root / "install"
    install.mkdir()
    shutil.copy2(fola, install / "fola")
    shutil.copy2(runtime, install / "fola-wasi.wasm")
    env = {k: v for k, v in os.environ.items() if k != "FOLA_WASM_RUNTIME"}
    result = subprocess.run([install / "fola", "build", "-o", root / "beside.wasm", hello], capture_output=True, text=True, env=env)
    assert result.returncode == 0, result.stderr
    assert wasi(root / "beside.wasm").stdout == "hello \n"
    (install / "fola-wasi.wasm").unlink()
    result = subprocess.run([install / "fola", "build", "-o", root / "beside.wasm", hello], capture_output=True, text=True, env=env)
    assert result.returncode == 1 and "zig build wasm" in result.stderr, result.stderr
    check("fola build finds fola-wasi.wasm beside the executable")

print(f"{checks} WASI runtime checks passed on {' '.join(host[:1])}")
