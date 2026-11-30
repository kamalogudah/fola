"""End-to-end tests for AOT static dependency loading.

    python3 tests/aot_dependencies.py FOLA FOLAC

Verifies that `folac --aot` and `fola build --aot` compile multi-file programs
with statically resolvable `require`/`require_relative` dependencies, match the
interpreter (both VM and tree-walker) on load order, duplicate-load behavior,
cycles, and local variable isolation, and reject unresolved or dynamic loads
with clear source-located diagnostics before invoking Zig.
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

fola, folac = [str(Path(p).resolve()) for p in sys.argv[1:3]]
checks = 0


def check(what):
    global checks
    checks += 1
    print(f"ok - {what}")


def run(argv, code=0, env=None, cwd=None):
    result = subprocess.run([str(a) for a in argv], capture_output=True, text=True, env=env, cwd=cwd)
    assert result.returncode == code, (argv, result.returncode, result.stdout, result.stderr)
    return result


def assert_parity(aot_bin, script, lib_dirs=(), env=None, cwd=None):
    native = run([aot_bin], env=env, cwd=cwd)
    i_flags = []
    for d in lib_dirs:
        i_flags.extend(["-I", str(d)])
    for engine in ("--vm", "--tree-walker"):
        interp = run([fola, "run", engine, *i_flags, script], env=env, cwd=cwd)
        assert (native.stdout, native.stderr, native.returncode) == (
            interp.stdout,
            interp.stderr,
            interp.returncode,
        ), (engine, native, interp)


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)

    # 1. Nested dependencies, load path (-I and FOLALIB), .fola before .rb,
    #    deduplication across path spellings, and per-file local isolation.
    nested = root / "nested"
    (nested / "sub").mkdir(parents=True)
    (nested / "lib").mkdir()
    (nested / "vendor").mkdir()
    main = nested / "main.fola"
    main.write_text(
        "secret = 1\n"
        'puts "main-start"\n'
        'puts require_relative("sub/a")\n'
        'puts require_relative("sub/a.fola")\n'
        'puts require_relative("./sub/../sub/a")\n'
        'puts require("b")\n'
        'puts require("b.rb")\n'
        'require "c"\n'
        "puts secret\n"
        'puts "main-end"\n'
    )
    (nested / "sub" / "a.fola").write_text(
        "secret = 42\n"
        'puts "a-start"\n'
        'require_relative "leaf"\n'
        "puts secret\n"
        'puts "a-end"\n'
    )
    (nested / "sub" / "leaf.rb").write_text('puts "leaf"\n')
    (nested / "lib" / "b.fola").write_text(
        'puts "b-fola"\n'
        'puts require_relative("../sub/leaf")\n'
    )
    (nested / "lib" / "b.rb").write_text('puts "b-rb"\n')
    (nested / "vendor" / "c.fola").write_text('puts "c-vendor"\n')

    env = {**os.environ, "FOLALIB": str(nested / "vendor")}
    nested_bin = root / "nested-app"
    emit_zig = root / "nested-app.zig"
    run(
        [folac, "--aot", "-I", str(nested / "lib"), "--emit-zig", emit_zig, "-o", nested_bin, main],
        env=env,
    )
    assert_parity(nested_bin, main, lib_dirs=(nested / "lib",), env=env)
    zig_source = emit_zig.read_text()
    assert str(main) in zig_source and "leaf.rb" in zig_source, zig_source
    check("nested dependencies, -I, FOLALIB, deduplication, and local isolation match interpreter")

    # 2. Diamond dependencies and symlink deduplication.
    diamond = root / "diamond"
    diamond.mkdir()
    d_main = diamond / "main.fola"
    d_main.write_text(
        'require_relative "left"\n'
        'require_relative "right"\n'
        'puts require_relative("shared_link")\n'
    )
    (diamond / "left.fola").write_text('puts "left"\nrequire_relative "shared"\n')
    (diamond / "right.fola").write_text('puts "right"\nputs require_relative("shared")\n')
    (diamond / "shared.fola").write_text('puts "shared"\n')
    os.symlink("shared.fola", diamond / "shared_link.fola")

    diamond_bin = root / "diamond-app"
    run([fola, "build", "--aot", "-o", diamond_bin, d_main])
    assert_parity(diamond_bin, d_main)
    check("diamond dependencies and symlink deduplication match interpreter via `fola build --aot`")

    # 3. Cycles: mutual cycle (a -> b -> a), self-cycle (a -> a), and entry cycle (main -> a -> main).
    cycles = root / "cycles"
    cycles.mkdir()
    c_main = cycles / "main.fola"
    c_main.write_text(
        'puts "m1"\n'
        'puts require_relative("a")\n'
        'puts "m2"\n'
    )
    (cycles / "a.fola").write_text(
        'puts "a1"\n'
        'puts require_relative("a")\n'
        'puts require_relative("b")\n'
        'puts "a2"\n'
    )
    (cycles / "b.fola").write_text(
        'puts "b1"\n'
        'puts require_relative("a")\n'
        'puts require_relative("main")\n'
        'puts "b2"\n'
    )
    cycles_bin = root / "cycles-app"
    run([folac, "--aot", "-o", cycles_bin, c_main])
    assert_parity(cycles_bin, c_main)
    check("self, mutual, and entry dependency cycles match interpreter")

    # 4. Conditional and loop-nested static requires execute lazily and at most once.
    ctrl = root / "ctrl"
    ctrl.mkdir()
    ctrl_main = ctrl / "main.fola"
    (ctrl / "once.fola").write_text('puts "once"\n')
    (ctrl / "never.fola").write_text('puts "never"\n')
    (ctrl / "empty.fola").write_text("unused_local = 99\n")
    ctrl_main.write_text(
        "if false\n"
        '  require_relative "never"\n'
        "end\n"
        'require_relative "empty"\n'
        "i = 0\n"
        "while i < 3\n"
        '  if require_relative("once")\n'
        "    puts 1\n"
        "  else\n"
        "    puts 0\n"
        "  end\n"
        "  i = i + 1\n"
        "end\n"
    )
    ctrl_bin = root / "ctrl-app"
    run([folac, "--aot", "-o", ctrl_bin, ctrl_main])
    assert_parity(ctrl_bin, ctrl_main)
    check("conditional, loop-nested, and side-effect-free required files match interpreter")

    # 5. Unresolved dependencies, dynamic loading, syntax errors, and unsupported
    #    constructs in nested dependencies fail with source locations BEFORE Zig runs.
    no_zig = {**os.environ, "FOLA_ZIG": "/nonexistent/zig-compiler"}

    missing_dir = root / "missing"
    missing_dir.mkdir()
    m_main = missing_dir / "main.fola"
    m_dep = missing_dir / "dep.fola"
    m_main.write_text('require_relative "dep"\n')
    m_dep.write_text('puts 1\nputs 2\nrequire_relative "no_such_leaf"\n')
    res = run([folac, "--aot", "-o", root / "missing-out", m_main], code=1, env=no_zig)
    assert f"{m_dep}:3: AOT:" in res.stderr and "no_such_leaf" in res.stderr, res.stderr
    assert "cannot run Zig" not in res.stderr, res.stderr
    assert not (root / "missing-out").exists()
    check("unresolved nested dependency reports exact file and line before Zig")

    dyn_cases = [
        ("dyn_var.fola", "x = 1\nrequire x\n", 2, "dynamic require"),
        ("dyn_rel.fola", 'require_relative "a" + "b"\n', 1, "dynamic require_relative"),
        ("dyn_load.fola", 'puts 1\nload "other.fola"\n', 2, "dynamic loading via 'load'"),
        ("dyn_kernel.fola", 'Kernel.require "other"\n', 1, "Kernel.require"),
        ("builtin.fola", 'require "json"\n', 1, "builtin library 'json'"),
    ]
    for filename, src, line, snippet in dyn_cases:
        script = root / filename
        out = root / (filename + ".out")
        script.write_text(src)
        res = run([folac, "--aot", "-o", out, script], code=1, env=no_zig)
        assert f"{script}:{line}: AOT:" in res.stderr and snippet in res.stderr, (filename, res.stderr)
        assert "cannot run Zig" not in res.stderr, (filename, res.stderr)
        assert not out.exists()
    check("dynamic loads and unsupported builtins produce source-located diagnostics before Zig")

    # Unsupported AOT statement inside a required file reports that required file's path & line.
    unsup_dir = root / "unsup"
    unsup_dir.mkdir()
    u_main = unsup_dir / "main.fola"
    u_dep = unsup_dir / "dep.fola"
    u_main.write_text('require_relative "dep"\n')
    u_dep.write_text("puts 1\nputs [1, 2]\n")
    res = run([folac, "--aot", "-o", root / "unsup-out", u_main], code=1, env=no_zig)
    assert f"{u_dep}:2: AOT:" in res.stderr, res.stderr
    assert "cannot run Zig" not in res.stderr, res.stderr
    assert not (root / "unsup-out").exists()
    check("unsupported AOT code inside a dependency preserves source path and line")

print(f"\nAll {checks} AOT dependency checks passed.")
