# Folagem package format v1

`folagem` is installed alongside `fola` by `zig build`. It resolves dependencies
from local directories, a local package store, or a configured HTTP registry,
and records the selected graph in `fola.lock`.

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
leading zeroes. Prerelease versions are not supported.
Each dependency has a unique name, a version constraint, and an optional source path.

Constraints accept exact versions, `=`, `>`, `>=`, `<`, `<=`, `~>`, and `*`.
One or two components are padded with zeroes: `>= 2.0` means `>= 2.0.0`.
Comma-separated predicates are combined with AND (`>= 1.2, < 2.0`). Pessimistic
constraints retain the major version for `~> 1.0` (`>= 1.0.0, < 2.0.0`) and the
major/minor versions for `~> 1.2.3` (`>= 1.2.3, < 1.3.0`). Empty, malformed,
prerelease, and unsupported constraints are rejected before resolution.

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
folagem update           # resolve fresh versions and replace fola.lock
folagem update strings   # refresh just the requested graph
```

A dependency's `path` is resolved relative to the package declaring it, not the
shell's working directory. Absolute paths are also accepted. Without `path`, the
source must exist at `$FOLAGEM_PATH/<name>/<version>/fola.gemspec`, with its sibling
`lib/` directory. `FOLAGEM_PATH` names a single local package store, not a URL.
For example, `FOLAGEM_PATH=/srv/folagems folagem install` can read
`/srv/folagems/strings/1.2.0/`. If no local store is configured, dependencies
without paths use `FOLAGEM_REGISTRY`. A configured local store takes precedence;
missing packages do not silently fall back to another source.

Named installs do not edit the manifest. An undeclared name uses `*`; it can
also be installed without a manifest. Resolution tries versions in descending
numeric order and backtracks when a later constraint or cycle invalidates an
earlier choice. Exactly one version/source per package name is selected.

The installer checks source identity and rejects unsatisfiable constraints,
cycles, or conflicting sources for the same name. It resolves the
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

## Lockfiles

A successful install writes deterministic JSON to `fola.lock`, including empty
graphs. It contains `format_version: 1`, a SHA-256 `request` fingerprint of the
requested dependencies and source configuration, and a name-sorted `packages`
list with exact `name`, `version`, and project-relative `source` paths. Sources
on another Windows volume remain absolute. The fingerprint is not a content
checksum or package signature.

When the request is unchanged, `install` reuses locked versions and verifies
their current metadata against all constraints. It fails rather than silently
upgrading an unusable locked graph. `update` ignores the lock and resolves fresh
versions. Changing root dependencies or source configuration triggers fresh
resolution on the next install. Named commands write a lock for only their
requested graph; a subsequent full install resolves the full manifest again.

The lock is replaced by an atomic rename only after successful installation;
resolution and staging failures leave the old lock intact. Existing installed
versions remain immutable and updates do not remove old versions. Invalid
lockfiles fail explicitly; `update` can regenerate them. Registry downloads are
cached under `.folagem/registry/<registry-url-sha256>/`. An unchanged locked
install works offline when all its cached packages are present. Relative
sources allow moving a project together with its cache without upgrading it.

## Registry API v1

`zig build` also installs `folagem-registry`, the reference server.
See the [deployment guide](../deploy/registry/README.md). Clients have no
default registry. Replace the example URL with your registry endpoint.

```sh
export FOLAGEM_REGISTRY=https://registry.example.org
export FOLAGEM_TOKEN=fgm_...                 # issued by the registry operator
export FOLAGEM_SIGNING_KEY=...               # from `folagem keygen`, if your account has a key
folagem search strings
folagem publish
folagem install
```

`publish` validates the current manifest and uploads only metadata and `lib/`.
Path dependencies, symbolic links, and special files cannot be published.
The token is optional and is sent as `Authorization: Bearer ...`; authentication
and authorization policy belong to the registry. HTTPS is required except for
HTTP on `localhost`, `127.0.0.1`, and `[::1]` for development. Redirects are not
followed. URLs must not contain credentials, queries, or fragments.

| Method and path | Request / response |
| --- | --- |
| `GET /api/v1/search?q=<percent-encoded-query>` | Returns `{"packages":[{"name","version","summary"}]}`; the CLI prints it. |
| `GET /api/v1/packages/<name>` | Returns `{"versions":["1.0.0","1.1.0"]}`. |
| `GET /api/v1/packages/<name>/<version>` | Returns the package bundle below. |
| `POST /api/v1/packages` | Accepts a package bundle; any 2xx response means success. |
| `GET /health` | Returns `{"status":"ok"}` (reference server). |

A bundle is JSON with `gemspec` containing the UTF-8 manifest as a **string** and
`files` containing library files, including binary assets encoded as standard
base64:

```json
{
  "gemspec": "{\"format_version\":1,\"name\":\"hello\",\"version\":\"1.0.0\",\"summary\":\"Hello\"}",
  "files": [{"path":"lib/hello.fola","content_base64":"cHV0cyAiaGkiCg=="}],
  "sha256": "<64 lowercase hex digits>",
  "signature": "<128 lowercase hex digits, optional>"
}
```

Downloads additionally carry `public_key` (the publisher's registered Ed25519
key, when signed), `publisher`, and `published_at` (Unix seconds); clients ignore
unknown bundle fields.

Responses and published bundles are limited to 16 MiB; metadata remains limited
to 1 MiB. Downloaded file paths must be unique, relative paths below `lib/`,
without empty, `.` or `..` components, NULs, or backslashes. Downloaded metadata
must match the requested name/version and cannot declare local paths. Downloads
are staged and validated before entering the cache.

### Checksums and signatures

`sha256` is the SHA-256 of the decoded content, independent of JSON and base64
encoding. Every field is prefixed by its byte length as an unsigned 64-bit
little-endian integer:

```text
SHA-256( "folagem-bundle-v1\n"
         || len(gemspec) || gemspec
         || for each file, sorted by path bytes: len(path) || path || len(data) || data )
```

Files must be sorted strictly ascending by path (which also forbids duplicates).
`folagem publish` computes the checksum, and the registry recomputes it and
rejects mismatches. `folagem install` recomputes it for every download and fails
with `PackageChecksumMismatch` before anything is written, so tampered storage or
transport is detected. A download without `sha256` fails with
`MissingPackageChecksum`.

A signature is an Ed25519 signature over the bytes
`"folagem-signature-v1\n" || <sha256 hex>`, hex-encoded. `folagem keygen` prints
a new secret seed (`FOLAGEM_SIGNING_KEY`) and public key; the secret never leaves
the publisher's machine. When `FOLAGEM_SIGNING_KEY` is set, `publish` signs.
Clients verify any signature present against the bundle's `public_key`, and
`FOLAGEM_REQUIRE_SIGNATURES=1` makes unsigned downloads fail with
`UnsignedPackage`. The public key is served by the same registry, so a signature
proves the upload came from the key registered for that account; it does not yet
protect against a compromised registry that also replaces keys. Clients do not pin
publisher keys.

### Publishing rules (reference server)

`folagem-registry` validates a publish completely before storing anything:

- **Authentication:** a token issued by `folagem-registry add-user`; only its
  SHA-256 is stored. The first publisher of a name owns it; other publishers get
  403 `NotPackageOwner`.
- **Manifest:** the `fola.gemspec` rules above, plus no path dependencies, no
  self-dependency, and every dependency constraint must be satisfied by a version
  already on the registry (`UnresolvableDependency`).
- **Payload:** at most 16 MiB and 10,000 files, safe sorted paths below `lib/`,
  valid base64, and an entry point `lib/<name>.fola`.
- **Integrity:** `sha256` must match. If the publisher's account has a public
  key, a valid signature is required; a signature from an account without a key
  is rejected.
- **Semantic versioning:** versions are immutable (409). A new version must be
  greater than every published version in its compatibility line, meaning the
  same major version or, before 1.0, the same `0.minor`. Maintenance releases to
  older lines remain possible: after `1.0.0`, `2.0.0`, `1.1.0` is accepted but
  after `1.1.0`, `1.0.5` is not (`VersionNotIncreasing`).

Rejections return `{"error":"<Name>","message":"<explanation>"}`, which the
CLI prints as `folagem: registry: <Name>: <explanation>`. Malformed requests and
integrity failures use 400, policy violations 422, and oversized uploads 413.
Stored records are written once by atomic, non-replacing rename.
`folagem-registry verify --root DIR` re-checks every stored checksum, signature,
and identity.

HTTP 401/403 reports `RegistryUnauthorized`, 404 reports `PackageNotFound`,
409 reports `PackageAlreadyPublished`, 400/413/422 report `PackageRejected`, and
other non-2xx statuses report `RegistryRequestFailed`. Transport and malformed
payload errors fail the command. No package code or lifecycle hooks execute
during registry operations.

## Verification

```sh
zig build test-folagem
zig build test-folagem-registry  # Python 3; runs folagem-registry on a loopback port
zig build
python3 tests/folagem_cli.py zig-out/bin/folagem zig-out/bin/fola
python3 tests/folagem_resolution.py zig-out/bin/folagem
```
