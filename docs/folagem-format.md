# Folagem package format v1

`folagem` is installed alongside `fola` by `zig build`. This first implementation
supports offline packages with exact versions. Version ranges, remote registry
access, archives, uninstall, and lockfiles belong to subsequent package-manager
work; they are not implemented here.

## Metadata

Every package has a UTF-8 JSON file named `fola.gemspec`. It is declarative data,
not executable Ruby or Fola code. Unknown fields and duplicate JSON keys are
errors. The maximum metadata size is 1 MiB.

```json
{
  "format_version": 1,
  "name": "greeting",
  "version": "0.1.0",
  "summary": "Greeting helpers",
  "authors": ["Your Name"],
  "license": "MIT",
  "dependencies": [
    {"name": "strings", "version": "1.2.0", "path": "../strings"}
  ]
}
```

`format_version`, `name`, `version`, and a nonblank `summary` are required.
`authors` defaults to an empty list, `license` to null, and `dependencies` to an
empty list. Names are 1–64 characters, start with a lowercase ASCII letter, and
contain only lowercase letters, digits, `_`, and `-`. Versions are three decimal
components (`major.minor.patch`), each fitting an unsigned 32-bit integer, without
leading zeroes. Prerelease versions and range constraints are not supported yet.
Each dependency has a unique name, an exact version, and an optional source path.

## Scaffolding

```sh
zig-out/bin/folagem init greeting
cd greeting
```

`folagem init` without a name creates `my_package/`. The destination must not
already exist. A scaffold contains:

```text
greeting/
  fola.gemspec
  README.md
  .gitignore
  lib/greeting.fola
  test/smoke.fola
```

Run its smoke script with `fola run -I lib test/smoke.fola`.

## Installation

Run commands from the directory containing the project's `fola.gemspec`:

```sh
folagem install          # all declared dependencies and their transitive dependencies
folagem install strings  # the strings package and its graph
```

A dependency's `path` is resolved relative to the package declaring it, not the
shell's working directory. Absolute paths are also accepted. Without `path`, the
source must exist at `$FOLAGEM_PATH/<name>/<version>/fola.gemspec`, with its sibling
`lib/` directory. `FOLAGEM_PATH` names a single local package store, not a URL.
For example, `FOLAGEM_PATH=/srv/folagems folagem install` can read
`/srv/folagems/strings/1.2.0/`. Named installs do not edit the manifest. A declared dependency uses its exact
version and source. An undeclared name selects the highest stable numeric version
available in the local store; it can also be installed in a directory without a
manifest. This selection is not a version-range solver.

The installer checks source identity, recursively resolves dependencies, and
rejects cycles or conflicting versions/sources for the same name. It resolves the
whole requested graph before staging payloads. Format v1 installs `fola.gemspec`
and the complete `lib/` tree, including library assets. Symbolic links and special
files in `lib/` are rejected; directory nesting is limited to 64 levels and a
graph to 256 packages. README files, tests, VCS data, and the source package's
`.folagem/` directory are not copied. No installation hooks are executed.

```text
.folagem/packages/
  strings-1.2.0/
    fola.gemspec
    lib/strings.fola
```

Each package is published by renaming a fully staged directory. Reinstalling an
existing version leaves it unchanged after validating its metadata identity;
versions are treated as immutable. All payloads are staged before publication,
but publication of an entire graph is not transactional. A publication failure
can leave earlier packages installed; rerunning the command is safe. Normal
failures clean staging. A process killed during staging may leave
`.folagem/packages/.installing`; remove that directory before retrying, after
checking that no other installer is running.

The interpreter does not automatically add installed libraries to its search
path yet. Pass the required library directories explicitly:

```sh
fola run -I .folagem/packages/strings-1.2.0/lib app.fola
```

Use `require "strings"` in `app.fola`. Repeat `-I` for transitive libraries, or
supply colon-separated paths through `FOLALIB` for `fola run`.

## Verification

```sh
zig build test-folagem
zig build
python3 tests/folagem_cli.py zig-out/bin/folagem zig-out/bin/fola
```
