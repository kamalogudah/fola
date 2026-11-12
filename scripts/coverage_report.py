#!/usr/bin/env python3
"""Summarise a merged kcov run and enforce the standard library threshold.

Usage: coverage_report.py <kcov merged dir> [threshold percent]

`zig build coverage` runs every test module under kcov and merges the runs
into one directory; this reads its `coverage.json`, prints line coverage for
each file in `src/vm/`, split into the standard library (the modules that
implement Fola classes and libraries) and the interpreter core (evaluator,
bytecode VM, values, GC), and exits non-zero when the standard library as a
whole, or any one standard library module outside `HOST_DEPENDENT`, is below
the threshold. It also writes `summary.md` (the same tables) next to
`coverage.json` for CI artifacts and pull request comments.
"""

import json
import os
import sys

# The interpreter itself rather than a library: the tree-walking evaluator,
# the bytecode VM and its data structures, the value representation, the
# garbage collector, the native-extension ABI, and test/bench drivers. Their
# coverage is reported but not held to the standard library threshold.
CORE = {
    "eval.zig",
    "vm.zig",
    "value.zig",
    "env.zig",
    "gc.zig",
    "gc_heap.zig",
    "frame.zig",
    "stack.zig",
    "constant_pool.zig",
    "instructions.zig",
    "inline_cache.zig",
    "intern.zig",
    "extension.zig",
    "extension_value.zig",
    "fola_ext.zig",
    "ffi_none.zig",
    "bench_e2e.zig",
    "vm_e2e_test.zig",
}


# Standard library modules whose untested lines can only run on another host,
# so the per-module floor doesn't apply to them (they still count toward the
# standard library total).
HOST_DEPENDENT = {
    # The JavaScript bridge only exists in the browser runtime
    # (fola-web.wasm); tests/web_runtime.mjs tests it there, under Node and
    # Chrome, where kcov can't follow.
    "js.zig": "browser runtime only (tested by tests/web_runtime.mjs)",
    # The preopen and random-number paths that differ run only on WASI
    # (tested by tests/wasi_runtime.py under wasmtime).
    "wasi.zig": "WASI-only paths (tested by tests/wasi_runtime.py)",
    # Which library-loading fallbacks run depends on the ICU packages
    # installed; the rest is big-endian byte swapping and ICU failures.
    "icu.zig": "paths depend on the installed ICU libraries",
}


def find_coverage_json(merged_dir):
    for candidate in ("kcov-merged/coverage.json", "coverage.json"):
        path = os.path.join(merged_dir, candidate)
        if os.path.exists(path):
            return path
    sys.exit(f"coverage_report: no coverage.json under {merged_dir}")


def table(title, rows):
    covered = sum(r[1] for r in rows)
    total = sum(r[2] for r in rows)
    pct = 100.0 * covered / total if total else 100.0
    lines = [f"### {title}: {pct:.2f}% ({covered}/{total} lines)", "", "| File | Coverage | Lines |", "|---|---:|---:|"]
    for name, c, t in sorted(rows, key=lambda r: (r[1] / r[2] if r[2] else 1.0, r[0])):
        lines.append(f"| {name} | {100.0 * c / t if t else 100.0:.2f}% | {c}/{t} |")
    return pct, "\n".join(lines)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    merged_dir = sys.argv[1]
    threshold = float(sys.argv[2]) if len(sys.argv) > 2 else 90.0
    path = find_coverage_json(merged_dir)
    with open(path) as f:
        data = json.load(f)

    stdlib, core = [], []
    for entry in data["files"]:
        name = os.path.basename(entry["file"])
        if os.path.basename(os.path.dirname(entry["file"])) != "vm":
            continue
        row = (name, int(entry["covered_lines"]), int(entry["total_lines"]))
        (core if name in CORE else stdlib).append(row)

    std_pct, std_table = table("Standard library", stdlib)
    _, core_table = table("Interpreter core", core)
    rows = stdlib + core
    total_pct = 100.0 * sum(r[1] for r in rows) / max(1, sum(r[2] for r in rows))
    low = [r for r in stdlib if r[2] and 100.0 * r[1] / r[2] < threshold]
    notes = "".join(f"- `{r[0]}` is below {threshold:g}%: {HOST_DEPENDENT[r[0]]}\n" for r in low if r[0] in HOST_DEPENDENT)
    failing = [r for r in low if r[0] not in HOST_DEPENDENT]
    report = f"## Coverage\n\nAll of `src/vm/`: {total_pct:.2f}%\n\n{std_table}\n\n{notes}\n{core_table}\n"
    print(report)
    with open(os.path.join(os.path.dirname(path), "summary.md"), "w") as f:
        f.write(report)
    print(f"HTML report: {os.path.join(os.path.dirname(path), 'index.html')}")
    if std_pct < threshold or failing:
        if std_pct < threshold:
            print(f"FAIL: standard library coverage {std_pct:.2f}% is below {threshold:g}%")
        for name, covered, total in failing:
            print(f"FAIL: {name} coverage {100.0 * covered / total:.2f}% is below {threshold:g}%")
        sys.exit(1)
    print(f"OK: standard library coverage {std_pct:.2f}%, and every module is at least {threshold:g}% (host-dependent modules excepted)")


if __name__ == "__main__":
    main()
