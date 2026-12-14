#!/usr/bin/env python3
"""Check that the runtime and standard library are documented.

Usage: check_docs.py [repo root]

Two checks, both run by `zig build check-docs` (and so by `zig build test`):

1. Inline API docs. Every `src/vm/*.zig` file opens with a `//!` module doc
   comment, and every public declaration (`pub fn`, `pub const`, `pub var`)
   reachable from outside its file has a `///` doc comment. Declarations
   nested in a private container (test helpers, file-local types) are not
   public API and are skipped.

2. Reference docs. Every Fola method a builtin class answers, as listed in
   `eval.zig`'s method enums and name tables, and in the method tables of
   the built-ins shared by both engines (`src/vm/builtins/*.zig`), is
   mentioned in `code` on that class's reference page under `docs/`. The
   `PAGES` and `SHARED_PAGES` tables below map each to its page; adding a
   method without documenting it fails the check.

Exits non-zero and lists every gap when either check fails.
"""

import glob
import os
import re
import sys

# Test and benchmark drivers: their public declarations are entry points for
# the test runner, not API.
SKIP_FILES = {"bench_e2e.zig", "vm_e2e_test.zig"}

# Shared built-in method table (`pub fn Name(comptime Cx: type) type` in
# src/vm/builtins/*.zig) -> the reference page that documents its methods.
SHARED_PAGES = {
    "Array": "docs/stdlib/array.md",
    "Hash": "docs/stdlib/hash.md",
    "String": "docs/stdlib/string.md",
    "Integer": "docs/stdlib/numeric.md",
    "Float": "docs/stdlib/numeric.md",
    "Symbol": "docs/stdlib/string.md",
    "Nil": "docs/stdlib/kernel.md",
    "Boolean": "docs/stdlib/kernel.md",
}

# Method enum in eval.zig -> the reference page that documents its methods.
PAGES = {
    # Core types
    "StringMethod": "docs/stdlib/string.md",
    "ArrayMethod": "docs/stdlib/array.md",
    "ArrayEnumMethod": "docs/stdlib/array.md",
    "HashMethod": "docs/stdlib/hash.md",
    # Files and I/O
    "FileClassMethod": "docs/stdlib/io.md",
    "FileMethod": "docs/stdlib/io.md",
    "FileStatMethod": "docs/stdlib/io.md",
    "DirClassMethod": "docs/stdlib/io.md",
    "FileTestMethod": "docs/stdlib/io.md",
    "FileUtilsMethod": "docs/stdlib/io.md",
    "PathnameClassMethod": "docs/stdlib/io.md",
    "PathnameMethod": "docs/stdlib/io.md",
    "TempfileClassMethod": "docs/stdlib/io.md",
    "TempfileMethod": "docs/stdlib/io.md",
    # Networking
    "SocketClassMethod": "docs/stdlib/net.md",
    "SocketMethod": "docs/stdlib/net.md",
    "UriModuleMethod": "docs/stdlib/net.md",
    "UriMethod": "docs/stdlib/net.md",
    "NetHttpClassMethod": "docs/stdlib/net.md",
    "NetHttpMethod": "docs/stdlib/net.md",
    "HttpMessageMethod": "docs/stdlib/net.md",
    # Time
    "TimeClassMethod": "docs/stdlib/time.md",
    "TimeMethod": "docs/stdlib/time.md",
    "DateClassMethod": "docs/stdlib/time.md",
    "DateMethod": "docs/stdlib/time.md",
    # Processes and the environment
    "ProcessClassMethod": "docs/stdlib/process.md",
    "ProcessStatusMethod": "docs/stdlib/process.md",
    "SignalClassMethod": "docs/stdlib/process.md",
    "EnvMethod": "docs/stdlib/process.md",
    # Data formats
    "JsonClassMethod": "docs/stdlib/formats.md",
    # Collections
    "HeapMethod": "docs/stdlib/collections.md",
    "PriorityQueueMethod": "docs/stdlib/collections.md",
    "SortedSetMethod": "docs/stdlib/collections.md",
    "SortedMapMethod": "docs/stdlib/collections.md",
    "LruMethod": "docs/stdlib/collections.md",
    "TrieMethod": "docs/stdlib/collections.md",
    # Concurrency
    "ThreadMethod": "docs/concurrency.md",
    "MutexMethod": "docs/concurrency.md",
    # Subsystems with their own guides
    "WasiMethod": "docs/webassembly.md",
    "JsModuleMethod": "docs/webassembly.md",
    "SqliteDatabaseMethod": "docs/databases.md",
    "SqliteStatementMethod": "docs/databases.md",
    "RedisMethod": "docs/databases.md",
    "ProfileMethod": "docs/profiling.md",
    "WebModuleMethod": "docs/stdlib/web.md",
    "WebRequestMethod": "docs/stdlib/web.md",
    "WebResponseMethod": "docs/stdlib/web.md",
    "WebBuilderMethod": "docs/stdlib/web.md",
    "WebRouterMethod": "docs/stdlib/web.md",
    "WebContextMethod": "docs/stdlib/web.md",
    "WebStaticMethod": "docs/stdlib/web.md",
    "WebTemplateClassMethod": "docs/stdlib/web.md",
    "WebTemplateMethod": "docs/stdlib/web.md",
    "WebSocketClassMethod": "docs/stdlib/web.md",
    "WebSocketMethod": "docs/stdlib/web.md",
    "DbPoolMethod": "docs/databases.md",
    "DbRelationMethod": "docs/databases.md",
    "DbModuleMethod": "docs/databases.md",
    "DbModelClassMethod": "docs/databases.md",
    "DbRecordMethod": "docs/databases.md",
    "DbCollectionMethod": "docs/databases.md",
    "DbErrorsMethod": "docs/databases.md",
    "DbMigrationMethod": "docs/databases.md",
    "CliClassMethod": "docs/cli.md",
    "CliColorMethod": "docs/cli.md",
    "CliBarMethod": "docs/cli.md",
    "CliSpinnerMethod": "docs/cli.md",
    "LoggerMethod": "docs/observability.md",
    "TelemetryMethod": "docs/observability.md",
    "SpanMethod": "docs/observability.md",
    "MetricsMethod": "docs/observability.md",
    "MetricMethod": "docs/observability.md",
    "HealthMethod": "docs/observability.md",
    "I18nMethod": "docs/i18n.md",
}


def indent(line):
    return len(line) - len(line.lstrip())


def is_public(lines, i):
    """Whether every container enclosing line `i` is itself public API."""
    level = indent(lines[i])
    j = i - 1
    while level > 0 and j >= 0:
        line = lines[j]
        if line.strip() and indent(line) < level:
            opener = line.strip()
            if opener.startswith("test ") or opener.startswith("test{"):
                return False
            if not (opener.startswith("pub ") or re.match(r"return (extern |packed )?(struct|union|enum|opaque)\b", opener)):
                # A private container, or a block inside a function body.
                return False
            level = indent(line)
        j -= 1
    return True


def has_doc(lines, i):
    j = i - 1
    # Plain `//` comments may sit between a doc comment and its declaration.
    while j >= 0 and lines[j].strip().startswith("//") and not lines[j].strip().startswith("///"):
        j -= 1
    return j >= 0 and lines[j].strip().startswith("///")


def check_inline(root):
    problems = []
    paths = glob.glob(os.path.join(root, "src/vm/*.zig")) + glob.glob(os.path.join(root, "src/vm/builtins/*.zig"))
    for path in sorted(paths):
        name = os.path.basename(path)
        if name in SKIP_FILES:
            continue
        rel = os.path.relpath(path, root)
        with open(path) as f:
            lines = f.read().split("\n")
        if not lines or not lines[0].startswith("//!"):
            problems.append(f"{rel}:1: missing `//!` module doc comment")
        for i, line in enumerate(lines):
            if re.match(r"\s*pub (fn|const|var) ", line) and is_public(lines, i) and not has_doc(lines, i):
                problems.append(f"{rel}:{i + 1}: undocumented: {line.strip()[:100]}")
    return problems


def enum_method_names(src):
    """Method enum name -> the Fola method names it dispatches."""
    result = {}
    for m in re.finditer(r"\n(?:pub )?const (\w*Method) = enum(?:\(\w+\))? \{", src):
        i, depth = m.end(), 1
        while depth:
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        body = re.sub(r"//[^\n]*", "", src[m.end() : i - 1])
        body = re.sub(r"\n\s*(pub )?fn .*", "", body, flags=re.S)
        mapped = re.findall(r'\.\{ "([^"]+)", ' + m.group(1) + r"\.", src)
        if mapped:
            names = set(mapped)
        else:
            tags = re.findall(r'(@"[^"]+"|\b[A-Za-z_]\w*\b)\s*(?:,|=|$)', body)
            names = {t[2:-1] if t.startswith("@") else t for t in tags}
        result[m.group(1)] = names
    return result


def shared_method_names(root):
    """Shared built-in table name -> the Fola method names it lists."""
    result = {}
    for path in sorted(glob.glob(os.path.join(root, "src/vm/builtins/*.zig"))):
        with open(path) as f:
            src = f.read()
        for m in re.finditer(r"\npub fn (\w+)\(comptime Cx: type\) type \{", src):
            table = src.find("b.Table(Cx, .{", m.end())
            end = src.find("\n        });", table)
            if table < 0 or end < 0:
                continue
            names = set(re.findall(r'\.\{ "([^"]+)", \w+ \}', src[table:end]))
            result.setdefault(m.group(1), set()).update(names)
    return result


def mentioned(text):
    """Every identifier or operator that appears inside `code` on a page."""
    found = set()
    spans = re.findall(r"`([^`\n]+)`", text) + re.findall(r"```.*?```", text, re.S)
    for span in spans:
        found.update(re.findall(r"[A-Za-z_]\w*[?!=]?|\[\]=?|<<|<=>|===?|=~|>>|<=|>=|[-+*/%&|^<>]", span))
        # An assignment through a setter, `obj.name = value` (or a bare
        # `name = value` heading a span), documents the `name=` method.
        found.update(m + "=" for m in re.findall(r"(?:^|\.)([A-Za-z_]\w*)\s*=(?![=~>])", span, re.M))
        # Indexing, `x[key]` and `x[key] = value`, documents `[]` and `[]=`.
        if re.search(r"[\w)\]]\[[^\]]*\]", span):
            found.add("[]")
        if re.search(r"[\w)\]]\[[^\]]*\]\s*=(?![=~>])", span):
            found.add("[]=")
    return found


def check_reference(root):
    problems = []
    with open(os.path.join(root, "src/vm/eval.zig")) as f:
        enums = enum_method_names(f.read())
    pages = {}
    for enum_name, names in sorted(enums.items()):
        page = PAGES.get(enum_name)
        if page is None:
            problems.append(f"src/vm/eval.zig: method enum {enum_name} has no reference page in scripts/check_docs.py PAGES")
            continue
        if page not in pages:
            path = os.path.join(root, page)
            if not os.path.exists(path):
                problems.append(f"{page}: missing (documents {enum_name})")
                pages[page] = None
                continue
            with open(path) as f:
                pages[page] = mentioned(f.read())
        if pages[page] is None:
            continue
        missing = sorted(n for n in names if n not in pages[page])
        if missing:
            problems.append(f"{page}: {enum_name} methods not documented: {' '.join(missing)}")
    for enum_name in sorted(set(PAGES) - set(enums)):
        problems.append(f"scripts/check_docs.py: PAGES names {enum_name}, which is no longer a method enum in eval.zig")
    shared = shared_method_names(root)
    for table, names in sorted(shared.items()):
        page = SHARED_PAGES.get(table)
        if page is None:
            problems.append(f"src/vm/builtins: method table {table} has no reference page in scripts/check_docs.py SHARED_PAGES")
            continue
        path = os.path.join(root, page)
        if not os.path.exists(path):
            problems.append(f"{page}: missing (documents {table})")
            continue
        with open(path) as f:
            documented = mentioned(f.read())
        missing = sorted(n for n in names if n not in documented)
        if missing:
            problems.append(f"{page}: {table} methods not documented: {' '.join(missing)}")
    for table in sorted(set(SHARED_PAGES) - set(shared)):
        problems.append(f"scripts/check_docs.py: SHARED_PAGES names {table}, which is no longer a method table in src/vm/builtins")
    return problems


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    problems = check_inline(root) + check_reference(root)
    for p in problems:
        print(p)
    if problems:
        print(f"check_docs: {len(problems)} problem(s)")
        sys.exit(1)
    print("check_docs: public runtime declarations and tracked method names have documentation")


if __name__ == "__main__":
    main()
