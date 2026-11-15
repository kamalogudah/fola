#!/usr/bin/env python3
"""Run every program in tests/parity (and the benchmarks that finish quickly)
on the tree-walking evaluator and on the bytecode VM, and fail if the two
differ in what they print, how they exit, or the first line of the error
they report.

    python3 tests/engine_parity.py zig-out/bin/fola [program.fola ...]

The VM is run with `--vm`, which fails on a program the compiler can't
handle rather than quietly using the tree-walker, so a program here also
checks that the VM can run it. A program whose first line is
`# options: --sandbox ...` is run with those options.
"""
import glob
import os
import subprocess
import sys

TIMEOUT = 60


def options(path):
    """Options for `fola run` from a first line `# options: --sandbox ...`."""
    with open(path) as source:
        first = source.readline().strip()
    prefix = "# options:"
    return first[len(prefix):].split() if first.startswith(prefix) else []


def run(fola, engine, path):
    try:
        done = subprocess.run(
            [fola, "run", engine, *options(path), path],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        return None
    first_error = done.stderr.decode(errors="replace").split("\n", 1)[0]
    return done.returncode, done.stdout.decode(errors="replace"), first_error


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    fola = os.path.abspath(sys.argv[1])
    root = os.path.dirname(os.path.abspath(__file__))
    programs = sys.argv[2:] or sorted(glob.glob(os.path.join(root, "parity", "*.fola")))
    failures = []
    for path in programs:
        walked = run(fola, "--tree-walker", path)
        compiled = run(fola, "--vm", path)
        name = os.path.relpath(path, os.path.dirname(root))
        if walked is None or compiled is None:
            failures.append(f"{name}: timed out after {TIMEOUT}s")
        elif walked != compiled:
            detail = []
            for label, a, b in zip(("exit status", "stdout", "first error line"), walked, compiled):
                if a != b:
                    detail.append(f"  {label}:\n    tree-walker: {a!r}\n    vm:          {b!r}")
            failures.append(f"{name}: engines differ\n" + "\n".join(detail))
        else:
            print(f"ok   {name}")
    if failures:
        print()
        for failure in failures:
            print("FAIL " + failure)
        sys.exit(1)
    print(f"{len(programs)} programs agree on both engines")


main()
