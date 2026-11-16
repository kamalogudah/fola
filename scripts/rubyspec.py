#!/usr/bin/env python3
"""Run ruby/spec against fola and report how many specs pass.

    scripts/rubyspec.py [--fola PATH] [-j N] [--timeout S] [--json FILE]
                        [--markdown FILE] [--top N] [PATH ...]

Each *_spec.rb under PATH (default: vendor/ruby-spec/core and
vendor/ruby-spec/language) runs in its own `fola spec --mspec FILE` process,
so a crash or hang in one file doesn't hide the others. A file ends in one of:

  pass       every example passed
  partial    some examples failed or raised
  loaderror  the file (or a fixture it requires) didn't load: unsupported
             syntax or a missing class/method at the top level
  timeout    ran longer than --timeout
  crash      the process died without reporting

Example counts only exist for files that loaded; `loaderror` files are the
unmeasured remainder, which is why they're reported on their own, with the
most common causes.
"""
import argparse
import collections
import concurrent.futures
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_PATHS = ["vendor/ruby-spec/core", "vendor/ruby-spec/language"]
RESULT = re.compile(r"^MSPEC-RESULT (.+) passed=(\d+) failed=(\d+) errored=(\d+)$")


def find_specs(paths):
    found = []
    for path in paths:
        if os.path.isfile(path):
            found.append(path)
            continue
        for base, _, names in os.walk(path):
            found.extend(os.path.join(base, n) for n in names if n.endswith("_spec.rb"))
    return sorted(found)


def run_file(fola, path, timeout):
    try:
        proc = subprocess.run(
            [fola, "spec", "--mspec", path],
            capture_output=True, text=True, timeout=timeout, cwd=ROOT, errors="replace",
        )
    except subprocess.TimeoutExpired:
        return {"file": path, "status": "timeout", "passed": 0, "failed": 0, "errored": 0, "detail": "timeout"}
    result = {"file": path, "status": "crash", "passed": 0, "failed": 0, "errored": 0, "detail": "", "failures": []}
    for line in proc.stdout.splitlines():
        m = RESULT.match(line)
        if m:
            result["passed"], result["failed"], result["errored"] = (int(m.group(i)) for i in (2, 3, 4))
            result["status"] = "pass" if result["failed"] + result["errored"] == 0 else "partial"
        elif line.startswith("MSPEC-LOADERROR "):
            result["status"] = "loaderror"
            result["detail"] = line.split(" :: ", 1)[-1]
        elif line.startswith(("MSPEC-FAIL ", "MSPEC-ERROR ")):
            result["failures"].append(line)
    if result["status"] == "crash":
        tail = (proc.stdout + proc.stderr).strip().splitlines()
        first = next((l for l in tail if l.strip()), "no output")
        kind = re.sub(r" at address .*", "", first)
        kind = re.sub(r"^thread \d+ ", "", kind)
        # The deepest frames are in the host, so name the first fola source
        # frame that isn't just the translator's recursion.
        frames = [re.search(r"src/([\w/]+\.zig):\d+:\d+: \S+ in (\w+)", l) for l in tail]
        frames = [f for f in frames if f]
        where = f" in {frames[0].group(2)} ({frames[0].group(1)})" if frames else ""
        result["detail"] = (kind + where)[:200]
    return result


def normalize(detail):
    """Group load errors by cause: drop quoted names and line numbers."""
    detail = re.sub(r"[\w/.-]*_spec\.rb:\d+: ", "", detail)
    detail = re.sub(r":\d+:", ":", detail)
    if "MSpecContext" in detail:
        return "mspec helper missing: " + (re.search(r"'([^']*)'", detail) or [None, "?"])[1]
    detail = re.sub(r"'[^']*'", "'_'", detail)
    detail = re.sub(r"uninitialized constant \S+", "uninitialized constant _", detail)
    return detail[:140]


def area(path):
    parts = path.split("/")
    # vendor/ruby-spec/<suite>/<dir>/...
    return "/".join(parts[2:4]) if len(parts) > 4 else "language"


def report(results, top):
    out = []
    by_status = collections.Counter(r["status"] for r in results)
    passed = sum(r["passed"] for r in results)
    failed = sum(r["failed"] for r in results)
    errored = sum(r["errored"] for r in results)
    measured = passed + failed + errored
    out.append("## ruby/spec on fola\n")
    out.append(f"Files: {len(results)}  " + "  ".join(f"{k}={by_status[k]}" for k in ("pass", "partial", "loaderror", "timeout", "crash")))
    pct = 100.0 * passed / measured if measured else 0.0
    out.append(f"Examples (files that loaded): {measured}  passed={passed} ({pct:.1f}%)  failed={failed}  errored={errored}")
    loaded = by_status["pass"] + by_status["partial"]
    out.append(f"Files that load: {loaded}/{len(results)} ({100.0 * loaded / max(len(results), 1):.1f}%)  fully passing: {by_status['pass']}\n")

    out.append("### Why files don't load\n")
    causes = collections.Counter(normalize(r["detail"]) for r in results if r["status"] in ("loaderror", "crash"))
    for cause, n in causes.most_common(top):
        out.append(f"- {n:5d}  {cause}")

    out.append("\n### Why examples fail\n")
    reasons = collections.Counter()
    for r in results:
        for line in r.get("failures", []):
            reasons[normalize(line.split(" :: ", 1)[-1])] += 1
    for cause, n in reasons.most_common(top):
        out.append(f"- {n:5d}  {cause}")

    out.append("\n### By area (files / loaded / fully passing / examples passed of run)\n")
    areas = collections.defaultdict(lambda: [0, 0, 0, 0, 0])
    for r in results:
        a = areas[area(r["file"])]
        a[0] += 1
        a[1] += r["status"] in ("pass", "partial")
        a[2] += r["status"] == "pass"
        a[3] += r["passed"]
        a[4] += r["passed"] + r["failed"] + r["errored"]
    out.append("| area | files | loaded | passing files | examples |")
    out.append("|---|---:|---:|---:|---:|")
    for name, (files, loaded_n, full, p, total) in sorted(areas.items()):
        out.append(f"| {name} | {files} | {loaded_n} | {full} | {p}/{total} |")
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("paths", nargs="*", default=DEFAULT_PATHS)
    parser.add_argument("--fola", default=os.path.join(ROOT, "zig-out/bin/fola"))
    parser.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 4)
    parser.add_argument("--timeout", type=float, default=20.0)
    parser.add_argument("--json", help="write per-file results here")
    parser.add_argument("--markdown", help="write the report here")
    parser.add_argument("--top", type=int, default=25)
    args = parser.parse_args()

    specs = find_specs([p if os.path.isabs(p) else os.path.join(ROOT, p) for p in args.paths])
    specs = [os.path.relpath(s, ROOT) for s in specs]
    if not specs:
        sys.exit("no *_spec.rb files found (is vendor/ruby-spec checked out? git submodule update --init)")
    print(f"running {len(specs)} spec files with {args.jobs} jobs...", file=sys.stderr)
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        results = list(pool.map(lambda s: run_file(args.fola, s, args.timeout), specs))
    text = report(results, args.top)
    print(text)
    if args.markdown:
        with open(args.markdown, "w") as f:
            f.write(text)
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=1)


if __name__ == "__main__":
    main()
