# Standard library reference

Everything here is built into the `fola` runtime: no gems to install, and a
`require` of a standard library name (`require 'json'`, `'socket'`,
`'fola/web'`, ...) is accepted but rarely needed. The APIs follow Ruby's
wherever Fola implements the same thing; each page lists exactly what is
implemented and calls out where Fola differs from Ruby.

## Core

| Page | Classes and modules |
|---|---|
| [Kernel, Object, Range, Regexp, exceptions](kernel.md) | `Kernel` functions (`puts`, `p`, `format`, `raise`, `require`, ...), `Object`, `Class`, `Method`, `Binding`, `Range`, `Enumerator::Lazy`, `Regexp`, `MatchData`, the exception hierarchy, and what isn't supported yet |
| [Integer, Float and Math](numeric.md) | `Integer` (arbitrary precision), `Float`, `Math`, `Rational`, `Complex` |
| [String and Symbol](string.md) | `String`, `Symbol` |
| [Array](array.md) | `Array` |
| [Hash](hash.md) | `Hash` |
| [Collections](collections.md) | `Heap`, `MinHeap`, `MaxHeap`, `PriorityQueue`, `SortedSet`, `SortedMap`, `LRUCache`, `Trie` |

## System

| Page | Classes and modules |
|---|---|
| [Files and directories](io.md) | `File`, `File::Stat`, `Dir`, `FileTest`, `FileUtils`, `Pathname`, `Tempfile` |
| [Processes, signals and the environment](process.md) | `Process`, `Process::Status`, `Signal`, `ENV`, `ARGV` |
| [Time, Date and DateTime](time.md) | `Time`, `Date`, `DateTime` |
| [Concurrency](../concurrency.md) | `Thread`, `Mutex`, `ConditionVariable`, `Queue`, `SizedQueue`, `Fiber`, `Ractor` |
| [Security](../security.md) | `Fola::Sandbox`, taint checking, `$SAFE` |
| [Cryptography](../crypto.md) | `Fola::Crypto` (SHA-2, HMAC, Argon2id passwords), `Random::Secure` |

## Data and networking

| Page | Classes and modules |
|---|---|
| [Data formats](formats.md) | `JSON`, `YAML`, `CSV`, `INI`, `Marshal` |
| [Networking](net.md) | `TCPSocket`, `TCPServer`, `UDPSocket`, `Socket`, `URI`, `Net::HTTP` |
| [Web framework](web.md) | `Fola::Web`: requests and responses, middleware, routing, templates, static files, WebSockets |
| [Databases](../databases.md) | `SQLite3`, the `Fola::DB` ORM (models, associations, validations, migrations, pooling), `Redis` |
| [Persistence](../persistence.md) | `PStore` (transactional object store), `DBM`, `SDBM` |
| [Background jobs](../jobs.md) | `Fola::Jobs` |

## Applications and tooling

| Page | Classes and modules |
|---|---|
| [Command line apps](../cli.md) | `Fola::CLI`, colors, tables, progress bars, spinners, shell completion |
| [Logging and observability](../observability.md) | `Fola::Logger`, `Fola::Telemetry` (OpenTelemetry tracing), `Fola::Metrics` (Prometheus), `Fola::Health` |
| [Internationalization](../i18n.md) | `I18n`, pluralization, localized dates and numbers, ICU collation and normalization |
| [Profiling](../profiling.md) | `Profile`, flame graphs |
| [Testing](../folaspec.md) | `FolaSpec` |
| [C FFI](../ffi.md) and [native extensions](../native_extensions.md) | `FFI::Library`, `FFI::Struct`, Zig/C extensions |
| [WebAssembly](../webassembly.md) | `WASI`, the `JS` bridge |

## Keeping the reference complete

`zig build check-docs` (part of `zig build test`) fails when:

- a public declaration in `src/vm/` has no `///` doc comment, or a file has
  no `//!` module comment; or
- a method listed in one of `src/vm/eval.zig`'s method enums or name tables
  isn't mentioned (in code formatting) on its reference page.

When you add a builtin method, document it on the page that
`scripts/check_docs.py` maps its method enum to; when you add a method
enum, add it to that map. `zig build coverage` measures test coverage of
the same code (see [CONTRIBUTING](../../CONTRIBUTING.md#test-coverage)).
