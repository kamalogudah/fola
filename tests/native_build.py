"""Native compilation tests: build standalone executables with `folac` and
run them, check they need nothing installed, and exercise the installer.

    python3 tests/native_build.py FOLAC RUNTIME_DIR INSTALL_SH

RUNTIME_DIR holds the runtimes (`zig build runtimes`), one directory per
target triple. This machine's must be there; other targets' are checked
(format and CPU) when present and run when a matching QEMU user emulator is
on PATH.
"""
from pathlib import Path
import os
import platform
import shutil
import struct
import subprocess
import sys
import tempfile

folac, runtime_dir, install_sh = [str(Path(p).resolve()) for p in sys.argv[1:4]]
fola = str(Path(folac).with_name("fola"))
os.environ["FOLA_RUNTIME_DIR"] = runtime_dir
os.environ.pop("FOLA_UPX", None)

checks = 0


def check(what):
    global checks
    checks += 1
    print(f"ok - {what}")


def run(argv, code=0, env=None, cwd=None, stdin=None):
    result = subprocess.run([str(a) for a in argv], capture_output=True, text=True, env=env, cwd=cwd, input=stdin)
    assert result.returncode == code, (argv, result.returncode, result.stdout, result.stderr)
    return result


def compile(script, output, *flags, code=0, env=None):
    return run([folac, *flags, "-o", output, script], code=code, env=env)


# --- ELF / Mach-O inspection -------------------------------------------------

def elf_info(path):
    """(machine, has PT_INTERP, section names) of a 64-bit little-endian ELF."""
    data = Path(path).read_bytes()
    assert data[:4] == b"\x7fELF" and data[4] == 2 and data[5] == 1, path
    machine = struct.unpack_from("<H", data, 18)[0]
    phoff, shoff = struct.unpack_from("<QQ", data, 32)
    phentsize, phnum, shentsize, shnum, shstrndx = struct.unpack_from("<HHHHH", data, 54)
    interp = any(struct.unpack_from("<I", data, phoff + i * phentsize)[0] == 3 for i in range(phnum))
    names = set()
    if shnum and shstrndx < shnum:
        str_off = struct.unpack_from("<Q", data, shoff + shstrndx * shentsize + 24)[0]
        for i in range(shnum):
            name_off = struct.unpack_from("<I", data, shoff + i * shentsize)[0]
            end = data.index(b"\0", str_off + name_off)
            names.add(data[str_off + name_off:end].decode())
    return machine, interp, names


EM_X86_64, EM_AARCH64 = 62, 183
MACHO_CPU = {0x01000007: "x86_64", 0x0100000C: "aarch64"}


def host_triples():
    arch = {"x86_64": "x86_64", "amd64": "x86_64", "aarch64": "aarch64", "arm64": "aarch64"}[platform.machine().lower()]
    if sys.platform.startswith("linux"):
        return arch, [f"{arch}-linux-gnu", f"{arch}-linux-musl"]
    return arch, [f"{arch}-macos"]


host_arch, host = host_triples()
for triple in host:
    for name in ("fola-runtime", "fola-runtime-debug"):
        assert (Path(runtime_dir) / triple / name).is_file(), f"missing runtime {triple}/{name}; run `zig build runtimes`"

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)

    # AOT string output agrees with the interpreter for escaped literals,
    # empty strings, and multiple output statements in one generated main.
    aot_values = root / "aot-values.fola"
    aot_values.write_text(
        'puts "quote: \\" slash \\\\\\nline"\n'
        'puts "already\\n"\n'
        'print ""\n'
        'puts 7\n'
    )
    aot_bin = root / "aot-values"
    compile(aot_values, aot_bin, "--aot")
    assert run([aot_bin]).stdout == run([fola, "run", aot_values]).stdout
    check("AOT string and integer output matches interpreter output")

    # The initial native subset includes local integer state, comparisons,
    # branches, and loops. Compare all observable process results.
    aot_control = root / "aot-control.fola"
    aot_control.write_text(
        "total = 0\n"
        "i = 1\n"
        "while i <= 5\n"
        "  total = total + i\n"
        "  i = i + 1\n"
        "end\n"
        "if total == 15\n"
        "  puts total\n"
        "else\n"
        "  puts 0\n"
        "end\n"
    )
    aot_control_bin = root / "aot-control"
    compile(aot_control, aot_control_bin, "--aot")
    interpreted = run([fola, "run", aot_control])
    native = run([aot_control])
    assert (native.stdout, native.stderr, native.returncode) == (interpreted.stdout, interpreted.stderr, interpreted.returncode), (native, interpreted)
    check("AOT arithmetic, comparison, branch, and loop match interpreter process output")

    aot_edges = root / "aot-edges.fola"
    aot_edges.write_text(
        "puts 0\n"
        "puts -7\n"
        "puts 9223372036854775807\n"
        "puts -9 / 2\n"
        "puts -9 % 2\n"
    )
    aot_edges_bin = root / "aot-edges"
    compile(aot_edges, aot_edges_bin, "--aot")
    interpreted = run([fola, "run", aot_edges])
    native = run([aot_edges_bin])
    assert (native.stdout, native.stderr, native.returncode) == (interpreted.stdout, interpreted.stderr, interpreted.returncode), (native, interpreted)
    check("AOT zero, negative, signed 64-bit limit, division, and modulo match interpreter")

    aot_zero_division = root / "aot-zero-division.fola"
    aot_zero_division.write_text("puts 1 / 0\n")
    aot_zero_division_bin = root / "aot-zero-division"
    compile(aot_zero_division, aot_zero_division_bin, "--aot")
    interpreted = run([fola, "run", aot_zero_division], code=1)
    native = run([aot_zero_division_bin], code=1)
    assert (native.stdout, native.stderr, native.returncode) == (interpreted.stdout, interpreted.stderr, interpreted.returncode), (native, interpreted)
    check("AOT division-by-zero error and exit status match interpreter")

    # Unsupported semantics fail before Zig compilation and identify source.
    aot_unsupported = root / "aot-unsupported.fola"
    aot_unsupported.write_text("puts [1, 2]\n")
    result = compile(aot_unsupported, root / "aot-unsupported", "--aot", code=1)
    assert f"{aot_unsupported}:1: AOT:" in result.stderr, result.stderr
    assert not (root / "aot-unsupported").exists()
    check("unsupported AOT values report source-located diagnostics")

    hello = root / "hello.fola"
    hello.write_text(
        'class Greeter\n'
        '  def initialize(name)\n'
        '    @name = name\n'
        '  end\n'
        '  def greet\n'
        '    "Hello, " + @name + "!"\n'
        '  end\n'
        'end\n'
        'puts Greeter.new(ARGV.first || "world").greet\n'
        'puts ARGV.size\n'
        'puts $0\n'
    )

    # --- the acceptance criterion: one file, runs with nothing else ---------
    static = root / "out" / "hello-static"
    result = compile(hello, static, "--release", "--static")
    assert "static, release" in result.stdout, result.stdout
    assert os.access(static, os.X_OK)
    if sys.platform.startswith("linux"):
        machine, interp, sections = elf_info(static)
        assert not interp, "a --static executable must not ask for a dynamic loader"
        assert ".symtab" not in sections and not any(s.startswith(".debug") for s in sections), sections
    # Moved elsewhere, with an empty environment and no Fola anywhere.
    alone = root / "elsewhere"
    alone.mkdir()
    shutil.copy2(static, alone / "app")
    result = run([alone / "app", "Fola", "two words"], env={}, cwd=alone)
    assert result.stdout == "Hello, Fola!\n2\nhello.fola\n", result.stdout
    check("--release --static builds one stripped executable that runs alone, with ARGV and $0")

    if sys.platform.startswith("linux"):
        dynamic = root / "hello-dyn"
        compile(hello, dynamic)
        machine, interp, sections = elf_info(dynamic)
        assert interp and ".symtab" in sections, "the default build links libc and keeps symbols"
        if shutil.which("ldd"):
            libs = run(["ldd", dynamic]).stdout
            for line in libs.splitlines():
                name = line.split()[0]
                assert any(k in name for k in ("linux-vdso", "ld-linux", "libc.so", "libm.so", "libpthread", "libdl", "librt")), libs
        assert run([dynamic]).stdout == "Hello, world!\n0\nhello.fola\n"
        check("the default build links only libc and keeps its symbols")

        release = root / "hello-rel"
        compile(hello, release, "--release")
        assert release.stat().st_size < dynamic.stat().st_size / 2, (release.stat().st_size, dynamic.stat().st_size)
        assert run([release, "x"]).stdout == "Hello, x!\n1\nhello.fola\n"
        check("--release is much smaller than the debug build")

    # Default output: the script's name without its extension.
    run([folac, hello])
    assert (root / "hello").is_file()
    assert run([root / "hello"]).stdout.startswith("Hello, world!")
    noext = root / "plain"
    noext.write_text("puts 42\n")
    run([folac, noext])
    assert noext.read_text() == "puts 42\n" and run([root / "plain.out"]).stdout == "42\n"
    # Rebuilding replaces the output, even while a copy of it runs.
    sleeper = root / "sleeper.fola"
    sleeper.write_text("sleep 2\nputs 'done'\n")
    compile(sleeper, root / "sleeper")
    running = subprocess.Popen([root / "sleeper"], stdout=subprocess.PIPE, text=True)
    compile(sleeper, root / "sleeper", "--release")
    assert running.communicate()[0] == "done\n"
    check("default output names; rebuilding over a running executable")

    # --- the program's behaviour carries over --------------------------------
    status = root / "status.fola"
    status.write_text("puts ENV['GREETING']\nexit 3\n")
    compile(status, root / "status", "--static")
    result = run([root / "status"], code=3, env={"GREETING": "hi"})
    assert result.stdout == "hi\n", result.stdout
    raise_ = root / "boom.fola"
    raise_.write_text("def go\n  raise ArgumentError, 'bad input'\nend\ntrap('EXIT') { puts 'cleanup' }\ngo\n")
    compile(raise_, root / "boom", "--static")
    result = run([root / "boom"], code=1)
    assert result.stdout == "cleanup\n" and "boom.fola: bad input" in result.stderr, (result.stdout, result.stderr)
    data = root / "data.fola"
    data.write_text("puts DATA.read.split.map(&:to_i).sum\n__END__\n1 2 3\n")
    compile(data, root / "data", "--static")
    assert run([root / "data"]).stdout == "6\n"
    gc = root / "gc.fola"
    gc.write_text(
        "keep = []\n"
        "2000.times do |i|\n"
        "  s = 'item' + i.to_s\n"
        "  keep << s if i % 10 == 0\n"
        "  junk = [s, s + 'x', { k: s }]\n"
        "end\n"
        "puts keep.size\nputs keep[150]\n"
    )
    compile(gc, root / "gc", "--static")
    result = run([root / "gc"], env={**os.environ, "FOLA_GC_STRESS": "25", "FOLA_GC_STATS": "1"})
    assert result.stdout == "200\nitem1500\n" and "collections" in result.stderr, (result.stdout, result.stderr)
    check("ENV, exit status, exceptions, the EXIT trap, DATA and the collector work in executables")

    # --- the bare runtime -----------------------------------------------------
    bare = Path(runtime_dir) / host[-1] / "fola-runtime"
    assert run([bare, "-e", "puts ARGV.join('+')", "a", "b"]).stdout == "a+b\n"
    assert run([bare, hello, "rt"]).stdout == "Hello, rt!\n1\n" + str(hello) + "\n"
    assert "usage: fola-runtime" in run([bare], code=2).stderr
    check("the bare runtime runs scripts and -e")

    # --- UPX ------------------------------------------------------------------
    # A stand-in that records how it was called and rewrites the file, as
    # UPX would; the program must still be found after it.
    shim = root / "fake-upx"
    shim.write_text(
        "#!/bin/sh\n"
        f"echo \"$@\" > '{root / 'upx-args'}'\n"
        "for last; do :; done\n"
        "printf 'packed' >> \"$last\"\n"
    )
    shim.chmod(0o755)
    packed = root / "hello-upx"
    result = compile(hello, packed, "--release", "--static", "--upx", env={**os.environ, "FOLA_UPX": str(shim)})
    assert "UPX" in result.stdout
    assert (root / "upx-args").read_text().startswith("--best"), (root / "upx-args").read_text()
    assert run([packed, "upx"]).stdout == "Hello, upx!\n1\nhello.fola\n"
    failing = root / "failing-upx"
    failing.write_text("#!/bin/sh\necho 'upx: NotCompressibleException' >&2\nexit 2\n")
    failing.chmod(0o755)
    result = compile(hello, root / "x", "--upx", code=1, env={**os.environ, "FOLA_UPX": str(failing)})
    assert "UPX failed" in result.stderr and "NotCompressible" in result.stderr, result.stderr
    result = compile(hello, root / "x", "--upx", code=1, env={**os.environ, "FOLA_UPX": str(root / "no-such-upx")})
    assert "can't run UPX" in result.stderr, result.stderr
    if shutil.which("upx") and sys.platform.startswith("linux"):
        real = root / "hello-real-upx"
        compile(hello, real, "--release", "--static", "--upx")
        assert real.stat().st_size < static.stat().st_size
        assert run([real, "upx"]).stdout == "Hello, upx!\n1\nhello.fola\n"
        check("--upx compresses with the real UPX, and the result runs")
    check("--upx runs UPX on the runtime, then appends the program; failures are reported")

    # --- cross-compilation ----------------------------------------------------
    crossed = 0
    for triple_dir in sorted(Path(runtime_dir).iterdir()):
        triple = triple_dir.name
        if triple in host or not (triple_dir / "fola-runtime").is_file():
            continue
        arch, os_name = triple.split("-")[:2]
        out = root / f"hello-{triple}"
        flags = ["--target", triple, "--release"]
        compile(hello, out, *flags)
        data = out.read_bytes()
        if os_name == "macos":
            magic, cpu = struct.unpack_from("<II", data, 0)
            assert magic == 0xFEEDFACF and MACHO_CPU.get(cpu) == arch, (triple, hex(magic), hex(cpu))
        else:
            machine, interp, _ = elf_info(out)
            assert machine == {"x86_64": EM_X86_64, "aarch64": EM_AARCH64}[arch], (triple, machine)
            assert interp == triple.endswith("-gnu"), triple
            qemu = shutil.which(f"qemu-{arch}") or shutil.which(f"qemu-{arch}-static")
            if qemu and triple.endswith("-musl"):
                assert run([qemu, out, "cross"]).stdout == "Hello, cross!\n1\nhello.fola\n"
        crossed += 1
    if crossed:
        check(f"cross-compiles for {crossed} other target(s) with the right format and CPU")
    else:
        print("SKIP: no other targets' runtimes (zig build runtimes -Druntime-targets=all)")

    # --- errors ---------------------------------------------------------------
    bad = root / "bad.fola"
    bad.write_text("def broken(\n")
    result = compile(bad, root / "bad", code=1)
    assert "bad.fola:" in result.stderr and not (root / "bad").exists(), result.stderr
    result = compile(hello, root / "x", "--target", "riscv64-plan9", code=1)
    assert "unsupported target 'riscv64-plan9'" in result.stderr, result.stderr
    result = compile(hello, root / "x", "--target", "aarch64-macos", "--static", code=1)
    assert "can't be fully static" in result.stderr, result.stderr
    result = compile(hello, root / "x", "--target", "aarch64-macos", "--upx", code=1)
    assert "macOS" in result.stderr, result.stderr
    result = compile(hello, root / "x.wasm", "--target", "wasm32-wasi", "--upx", code=1)
    assert "native executables only" in result.stderr, result.stderr
    result = compile(hello, root / "x", "--target", "aarch64-linux", code=1,
                     env={**os.environ, "FOLA_RUNTIME_DIR": str(root / "empty")})
    assert "zig build runtimes -Druntime-targets=aarch64-linux-gnu" in result.stderr, result.stderr
    result = compile(hello, root / "x", "--runtime", static, code=1)
    assert "already contains a program" in result.stderr, result.stderr
    result = compile(hello, root / "x", "--runtime", hello, code=1)
    assert "not a native executable" in result.stderr, result.stderr
    if sys.platform.startswith("linux") and crossed:
        mac = next((d for d in Path(runtime_dir).iterdir() if d.name.endswith("-macos")), None)
        if mac:
            result = compile(hello, root / "x", "--runtime", mac / "fola-runtime", code=1)
            assert "another operating system" in result.stderr, result.stderr
    result = run([folac, "--bogus", hello], code=1)
    assert "unknown option '--bogus'" in result.stderr
    assert "--target TARGET" in run([folac, "--help"]).stdout
    check("folac reports bad scripts, targets, flags and runtimes")

    # --- the installer --------------------------------------------------------
    tree = Path(folac).parent.parent  # the install prefix folac came from
    prefix = root / "prefix"
    env = {k: v for k, v in os.environ.items() if k != "FOLA_RUNTIME_DIR"}
    result = run(["sh", install_sh, "--from", tree, "--prefix", prefix], env=env)
    assert "Installed Fola" in result.stdout, result.stdout
    for name in ("fola", "folac"):
        assert os.access(prefix / "bin" / name, os.X_OK), name
    for triple in host:
        assert (prefix / "lib/fola/runtime" / triple / "fola-runtime").is_file()
    run([prefix / "bin/folac", "--static", "--release", "-o", root / "installed-app", hello], env=env)
    assert run([root / "installed-app"], env={}).stdout == "Hello, world!\n0\nhello.fola\n"
    # Installing again is fine; uninstalling removes everything it put there.
    run(["sh", install_sh, "--from", tree, "--prefix", prefix], env=env)
    (prefix / "bin" / "unrelated").write_text("keep me")
    run(["sh", install_sh, "--uninstall", "--prefix", prefix], env=env)
    assert not (prefix / "bin/folac").exists() and not (prefix / "lib/fola").exists()
    assert (prefix / "bin/unrelated").read_text() == "keep me"
    assert "no Fola installation" in run(["sh", install_sh, "--uninstall", "--prefix", prefix], code=1, env=env).stderr
    check("install.sh installs folac with its runtimes (found without FOLA_RUNTIME_DIR) and uninstalls")

print(f"{checks} native compilation checks passed")
