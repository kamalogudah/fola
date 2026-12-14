# Fola roadmap

Fola runs Ruby-like source through a bytecode VM or a tree-walking evaluator.
For usage and current limitations see the [README](README.md#current-status).
The items here are open work. Targets are proposals, and experiments can end
with a decision to keep the current implementation.

## Priorities

Reviewed against `624d2d6` on 14 December 2026. Start with reproducible failures,
library loading and a fresh performance baseline. Measure calls across the
VM and evaluator before choosing the first optimization. Defer a JIT and a
collector rewrite until there is evidence that either addresses a bottleneck.

| Order | Work | Evidence needed to move on |
|---|---|---|
| First | [Execution and loading](#execution-and-loading) | Regression tests for each failure on both engines |
| In parallel | [Benchmark protocol](#benchmark-protocol) and dispatch counters | Validated samples by engine and a ranked list of expensive calls |
| Next | [Ruby compatibility](#ruby-compatibility) | Per-engine results, migration examples and a working application fixture |
| After measurement | [VM experiments](#vm-experiments) | Correct output and repeatable gains on the selected workload |
| Separate track | [Typed compilation](#typed-compilation) | An explicit source subset and behavioral tests for generated code |
| Before release | [Packages and distribution](#packages-and-distribution) and [release checklist](#release-checklist) | Tested artifacts, published limitations and a support policy |

## Execution and loading

- [ ] Restore a passing test baseline. In [threads_with_builtins.fola](tests/parity/threads_with_builtins.fola)
  the VM raised `TypeError` before printing the final queue sum of 60.
  Isolate the failing operation and compare both engines under a timeout.
  Reconcile the [end-to-end tests](src/root.zig) for uncaught `throw` and
  `defined?(File::SEPARATOR)` with the intended Ruby behavior. Investigate
  stalled test runs separately.
- [ ] Prevent a successful `fola run` after an unsupported statement is skipped.
  On the VM, `undef foo; puts 42` printed a translator diagnostic, printed
  `42` and exited zero. Cover parser errors and translator diagnostics in
  auto, VM and evaluator modes. Test that later statements cannot run after
  invalid input. Preserve the ability to inspect a partial tree with `parse`.
- [ ] Investigate the VM crash observed with `p Actor.new { 42 }.take`.
  Repeat with `Ractor`, delayed receivers, early completion, exceptions and
  forced GC. Bound waits and verify isolation failures raise an exception.
  Exercise thread shutdown, lock release, `ensure` and blocking I/O separately.
- [ ] Register `csv` and `yaml` in the [shared loader](src/vm/loading.zig).
  Both parsers work directly, but neither name is registered. Test first
  load, repeated load, the `.rb` suffix, a single loaded-feature entry and
  shadowing by a file on the load path. Parse quoted CSV and nested YAML
  after loading on both engines. Update the [format guide](docs/stdlib/formats.md)
  when the tests pass.
- [ ] Make engine selection observable. Report the requested engine, actual
  engine and reason for fallback. Cover profiling, FolaSpec detection and
  sandbox options. Decide how to handle a strict VM request with `--profile`,
  which currently selects the evaluator.

## Benchmark protocol

The [historical CLI timings](bench/README.md) compare the tree walker with
Ruby. The [in-process results](docs/benchmarks.md) compare the VM with the
evaluator on recursive programs and exclude the frontend. Neither establishes
current VM performance against CRuby or YJIT.

- [ ] Extend [bench/run.sh](bench/run.sh) or add a companion runner. Preserve
  the current flags. A wrong first line with a correct last line, nonzero exit,
  timeout, unavailable YJIT or rejected VM program must suppress the ratio.
- [ ] Add opt-in counters for VM instructions, shared methods, evaluator
  calls and block callbacks. Report the ten most frequent bridged calls,
  inclusive time and allocations separately from whole-program fallback.
  Use machine-readable stderr or a separate file. Check stdout and measure
  overhead with counters on and off.

Use the [build prerequisites](README.md#prerequisites) and a quiet Linux reference host. The shell suite uses GNU utilities. Record the Ruby patch version and gem versions, Zig version, Git and Prism SHAs, compiler flags, CPU, OS, governor, available memory and environment overrides. Pin the same versions on both sides of a change.

```bash
git submodule update --init --recursive
ruby vendor/prism/templates/template.rb
zig build -Doptimize=ReleaseFast
ruby -v
zig version
git rev-parse HEAD
git submodule status vendor/prism
ruby --yjit -e 'abort unless defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?'
# Omit -y and mark YJIT unavailable if the probe fails.
FOLA_ENGINE=auto bash bench/run.sh -n 5 -y -m
FOLA_ENGINE=vm bash bench/run.sh -n 5 -m
FOLA_ENGINE=tree_walker bash bench/run.sh -n 5 -m
zig build bench -Doptimize=ReleaseFast
FOLA_ENGINE=vm bash bench/stdlib.sh -n 20000
FOLA_ENGINE=tree_walker bash bench/stdlib.sh -l
```

The shell suite provides a quick best-of-N check against the last output line. For a decision-grade comparison, extend the runner with these rules.

1. Run CRuby with `--disable-yjit`, verified `--yjit`, Fola auto, `run --vm` and `run --tree-walker` separately. Clear inherited `RUBYOPT`, profiling and GC overrides. Use identical scripts and input sizes. Log strict failures even when auto succeeds.
2. Compare full deterministic stdout and exit status against a reference fixture. Check stderr and exception class for error cases. Use a checksum for large results. Never time a failed workload as a win.
3. Separate empty-process startup, end-to-end commands and steady-state in-process work. Warm up inside the same process for YJIT. Discard one initial round and collect at least nine randomized rounds per mode. Report median, median absolute deviation, peak RSS and raw samples. For latency workloads collect enough iterations for p95 and p99.
4. Store one record per revision, workload and engine with input size, requested and actual engine, fallback reason, reference digest, sample times, memory units and validation status. Compute ratios as median Fola time divided by median reference time. Values below one favour Fola.
5. Split setup from traversal in `blocks` and `sieve`. Cover `fib`, `loop`, `objects`, `hash` and `strcat` at small and large sizes. Include a JSON parse/filter/serialize workload with explicit key options, CSV quoted rows, a fixed CLI input and a loopback HTTP fixture. Keep network and disk variability outside compute-only timings.

### Proposed targets

| Workload | First target versus CRuby without YJIT | Longer-term comparison |
|---|---|---|
| Integer loops and strings | ≤ 1.20× elapsed time each | Beat CRuby on both |
| Objects and collections | ≤ 1.50× each | Match CRuby |
| Cold startup | Beat CRuby on the reference host | Under 10 ms there |
| Typed native subset | Beat CRuby on supported inputs | Compare to warmed YJIT and report build cost |

Treat these as planning targets. For a performance-only change, aim for ≥10% improvement on the intended case across three sessions. Investigate unrelated slowdowns over 5% or material RSS growth and repeat noisy samples. Keep timing thresholds advisory on shared CI. Wrong output, silent fallback in strict mode and new parity failures block acceptance.

## Ruby compatibility

- [ ] Rerun [ruby/spec](docs/ruby-spec.md) for core, language and library.
  Update the [dated report](ruby_spec_status.md) with revisions, guard versions,
  skips, load errors, crashes, timeouts and example totals. Separate shim
  failures from runtime differences. Turn high-impact failures into small
  [parity tests](tests/parity).
- [ ] Compare the [registered paths](#ruby-40-load-path-inventory) plus CSV
  and YAML with CRuby. Test loading, constant lookup, methods, return types,
  exceptions and edge cases separately. A registered name alone proves only
  that the loader recognizes it.

### Language and core types

- [ ] Extend bytecode support for block `redo`, `when *list`, `defined?` and
  forwarding a named block to another call. Keep loop `redo` as a control.
  Include side effects, nested handlers and `ensure` in each applicable fixture.
- [ ] Cover mixed singleton-class bodies, visibility, anonymous splats,
  nonlocal `for` targets, shorthand hashes and rescue bindings. Distinguish
  translator failures from compiler rejection and missing runtime methods.
  Generate a per-engine support table from executable examples.
- [ ] Resolve string mutation, byte versus character indexing, encoding,
  frozen object enforcement and JSON key defaults. Audit callers and publish
  migration examples before changing semantics. Test Hash defaults, unordered
  `Set`, Array operators, regexp flags, lazy quantifiers and missing String
  methods against representative Ruby programs.
- [ ] Test CSV headers, converters and streaming separately. Define a safe
  YAML loading contract and test aliases, tags, malformed inputs and large
  documents. Evaluate streaming JSON with bounded memory.
- [ ] Add coverage for VM debugging and bindings, native extension loading
  and block lifetimes. Test each feature with explicit engines before
  advertising it as available in both.

### Compatibility fixtures

Run one fresh process per fixture and engine. Keep expected Ruby output, actual output, exception class and implementation revision. Compare nondeterministic results by type and invariant. Classify each case as passed, partial, missing, intentional difference with rationale, unavailable on the reference host or untested. Publish counts per category and the denominator. Two Fola engines agreeing with each other can still disagree with Ruby.

| Probe | Expected evidence |
|---|---|
| `CSV.parse` on quoted commas, quotes, CRLF and multiline fields | Compare rows and malformed-input errors. Track headers, converters and streaming individually. |
| `require "yaml"` and parse a nested mapping | Separate loader success, Fola parse output and Ruby `safe_load` behaviour. Define permitted types and alias handling before expanding deserialization. |
| `JSON.parse('{"a":1}')["a"]` | Ruby returns 1. Compare explicit true and false for `symbolize_names`, nested arrays and generation round trips. Audit Fola callers before changing defaults. |
| `SecureRandom.hex(8)` and `SecureRandom.uuid` | Expose the missing Ruby constant and check lengths, format and error cases. Preserve existing `Random::Secure` callers. |
| `s = "a".dup`, `t = s`, then `s << "b"` | Compare both aliases and identity, then test indexed assignment, encoding and frozen receivers. Keep mutation decisions separate from concatenation benchmarks. |
| Marshal | Mark the Fola format explicitly. Test version identification, unknown input and local round trips. Require a separate interoperability decision before promising Ruby payload support. |

### Library backlog by use case

Prefer small Ruby-facing adapters when existing Fola APIs have matching semantics. Implement pure language modules where practical. Reserve Zig implementations for runtime primitives, system access and measured hot paths. Keep platform-specific dependencies optional.

| Stage | Libraries | First acceptance example and dependencies |
|---|---|---|
| A · IO and data | StringIO, Digest, Base64, BigDecimal | In-memory read, seek, rewind, EOF and encoding tests. Known SHA-256 vectors and strict Base64 round trips. Verify decimal arithmetic, rounding and precision without Float conversion. |
| A · CLI | Logger, OptionParser, Benchmark, OpenStruct | Capture filtered logs in StringIO, parse flags and remaining ARGV, use a monotonic clock and test missing attributes. |
| A · Formats and processes | Zlib, Open3, ERB, StringScanner | Round-trip compressed streams and reject bad data. Capture both output streams and process status without blocking. Check escaping, bindings and scanner positions. |
| B · Network | IPAddr, Resolv, OpenSSL, OpenURI, IO wait and nonblock | IPv4/IPv6 fixtures, loopback DNS, certificate validation failures, redirects, readiness and timeouts. Verify sandbox policy. Review dependencies and portability before choosing a networking library. |
| B · Protocols and time | Net::SMTP, Net::IMAP, Net::POP, Net::FTP, Timeout | Use local scripted peers with bounded waits and disconnects. Specify cancellation and cleanup before introducing asynchronous interruption. |
| C · Language support | Forwardable, Delegator, Singleton, Monitor, WeakRef, ObjectSpace extensions | Test argument forwarding, reentrancy, GC reachability and reflection. Gate runtime-specific details on documented support. |
| C · Tooling | Ripper, Prism API, Coverage, Rake, Minitest, RDoc, Fiddle, package tools | Parse a fixture, run a small task and test suite, generate docs and validate native handle lifetimes. Track source compatibility separately from tooling equivalents. |

Start with StringIO and Digest. Consider legacy digest algorithms only for compatibility fixtures. Use actual import failures from target applications to order the remaining work. Track the wider inventory below without promising all entries for version 1.0.

## VM experiments

The [architecture overview](docs/architecture.md) describes the frontend and runtime. Distinguish two kinds of fallback. Unsupported compilation can send the entire script to the evaluator. Within compiled code, [vm_bridge.zig](src/vm/vm_bridge.zig) can invoke evaluator methods that call back into the VM. Count each separately.

### Shared built-ins and blocks

[Array append via the << operator](src/vm/vm.zig) already calls `list.append` in the VM. Use it as the direct control against `array.push(x)`. Confirm dispatch for each with counters before selecting a migration. [Array and Hash indexing](src/vm/vm.zig) also have direct cases.

The [bridge](src/vm/eval.zig) constructs a scope, argument names, local reads and an AST call node for already evaluated values. [blocks.fola](bench/blocks.fola) performs 200,000 appends before three outer collection calls. Count callbacks per element independently from bridge entries per collection. Time the empty block, a single traversal and the full chain.

- [ ] Rank candidates by inclusive time, allocations and call count. Trace the actual route for each before moving it into [shared built-ins](src/vm/builtins.zig) or [collection methods](src/vm/builtins/collections.zig).
- [ ] Candidate calls include Array `push`, `each`, `map`, `select`, `reduce`, Hash `each`, `fetch`, `merge`, `keys`, `values`, String `split`, `gsub`, `strip`, `include?`, and Range `each`, `map`, `select`. Use shared methods such as `Integer#times` as controls.
- [ ] Preserve receiver identity, empty inputs, mutation, frozen receivers, enumerators without blocks, overridden methods, block argument binding, `break`, `next`, nonlocal returns and exceptions. Force collection during callbacks. Preserve intermediate arrays and observable side effects.
- [ ] Show the chosen path no longer crosses the bridge for supported cases. Keep a fallback for other argument types and compare with the original implementation.

### Object storage

[Object fields](src/vm/value.zig) use string-keyed maps. Split [objects.fola](bench/objects.fola) into allocation-only, repeated read/write and method-only variants. If field hashing dominates, prototype shapes. A Point created in a consistent order might store `@x` at slot 0 and `@y` at slot 1. Guard each cached slot with layout identity. Transition when fields appear in a different order and keep a dynamic map for irregular cases.

- [ ] Test unset fields, reflection, deletion and re-addition, inheritance, singleton methods, reopened classes and GC tracing. Measure retained layout metadata after many distinct field orders. Reject an unbounded cache.
- [ ] Report allocations per object, bytes retained, method calls per second and field accesses per second. Keep the simpler representation if benefits disappear in the mixed program.

### Lookup and bytecode

- [ ] Avoid repeated cache misses. [callSharedBuiltin](src/vm/vm.zig) inserts or looks up a cache entry and removes it when no shared method exists, even before direct indexing. Try a cached miss per receiver kind that continues normal dispatch. Then test dense per-site cache slots for [method lookup](src/vm/vm.zig). Preserve method invalidation and test alternating receiver types. Use hash and sieve as controls.

- [ ] Reduce instructions per loop. The [compiler](src/compiler/compiler.zig) folds integer constants and the [VM](src/vm/vm.zig) specializes arithmetic. Count opcode pairs before fusing local increments or comparison and branch. Test overflow promotion, floats, operator overrides and source locations. Revisit [issue 228](https://github.com/kamalogudah/fola/issues/228) by individual feature. Keep AOT measurements separate from VM improvements.
- [ ] Compare a labelled switch with current dispatch only after measuring dispatch time. Track bytecode size, instructions executed, branch misses where available, compile latency and rollback path. Check disassembly, jump targets, stack depth, exception handlers and backtraces.

### Representative workloads

- [ ] Publish the object, block, string/array and sustained allocation results
  from [the in-process suite](src/vm/bench_e2e.zig) alongside recursion.
  Extend [stdlib benchmarks](bench/stdlib.fola) with verified cases such as
  `Array#tally` and `String#scan`. Keep a Python comparison optional and
  separate from the Ruby baseline.

### Allocation and GC

- [ ] Measure allocated bytes and objects by type, live heap after collection, peak RSS, collection frequency, pause distribution and fraction of wall time in GC. Run fixed live-set and growing live-set controls.
- [ ] Remove temporary allocations first. Compare small object pools only after the profile identifies a high-volume allocation class. Verify cleanup on error, callbacks, stack relocation and native handles.
- [ ] Use the [stdlib memory check](bench/stdlib.sh) at N and 10N (live heap statistics require the tree walker) and the existing long-running benchmark. Investigate persistent growth after warm-up with a fixed live set. RSS alone cannot distinguish retained allocator pages from reachable objects.
- [ ] If pauses still dominate, write a separate generational GC proposal covering root enumeration, write barriers, old-to-young references, FFI and stress tests before implementation.

## Typed compilation

- [ ] Connect the [annotation syntax](docs/type-system.md) to source parsing.
  Check parameters, returns, local declarations, unions, generics and nilable
  types with source locations. Preserve ordinary Ruby-style keyword arguments
  and unannotated programs.

Keep the evaluator as a behavioural reference, the VM as the default execution path and typed AOT as a separate track. The existing [folac entry point](src/folac_main.zig) delegates to the build CLI. A standalone executable alone does not demonstrate specialized machine code for user functions.

1. Define the supported subset and explicit rejection behaviour in [#263](https://github.com/kamalogudah/fola/issues/263). Document how typed inputs reach the compiler while annotation syntax remains incomplete.
2. Coordinate [Zig generation #264](https://github.com/kamalogudah/fola/issues/264) with the [runtime shim #261](https://github.com/kamalogudah/fola/issues/261). Share behavioural fixtures for values, errors, allocation and cleanup.
3. Validate [typed lowering #262](https://github.com/kamalogudah/fola/issues/262) against VM and evaluator outputs, including overflow, recursion and unsupported dynamic dispatch. Add [dependencies, IO and FFI #260](https://github.com/kamalogudah/fola/issues/260) behind explicit capability tests.
4. Reuse the measurement criteria from [#269](https://github.com/kamalogudah/fola/issues/269). Publish generation time, Zig compile time, executable size, cold launch, throughput, RSS and break-even invocation count. Compare only the common supported subset. Record host-native and WebAssembly results separately.

## Packages and distribution

- [ ] Add `folagem uninstall` with tests for shared dependencies, local paths
  and lockfiles. Test automatic load-path setup for installed libraries. Test client key pinning and key rotation independently of checksums.
- [ ] Verify the public registry deployment, recovery from backups and operator
  procedures before advertising a live endpoint. Evaluate whether the existing
  source denylist needs broader package scanning.
- [ ] Test packaged applications with external files and optional native
  dependencies. Resolve macOS signing of the appended payload. Verify each
  release archive and installer on its target, including experimental Windows
  artifacts. Test any proposed Ruby C extension compatibility separately
  from [Fola’s own ABI](docs/native_extensions.md).
- [ ] Review FolaSpec assertion helpers and benchmark integration against real
  suites. Keep Minitest compatibility separate from the FolaSpec DSL.

## Release checklist

- [ ] Run the existing [CI checks](.github/workflows/ci.yml) on supported hosts. For runtime changes run `zig build test`, `zig build test-parity` and `zig build test-vm-gc-stress`. Keep the Linux `zig build coverage` floor of 90% for the standard library and its modules. Use `zig build check-docs` for public APIs.
- [ ] Exercise native, WASI and browser builds for changed shared code. Test optional dependencies present and absent. Add a small end-to-end CLI and a JSON/HTTP application fixture with fixed inputs.
- [ ] Retain raw benchmark artifacts and failed cases. Show baseline and candidate commits, workload sizes, chosen engine and a rollback plan. Use dedicated hardware for scheduled comparisons.
- [ ] Review user-visible changes against [CONTRIBUTING.md](CONTRIBUTING.md). Update the reference, migration notes and changelog together. Coordinate documentation and release work with [#47](https://github.com/kamalogudah/fola/issues/47) and [#48](https://github.com/kamalogudah/fola/issues/48).
- [ ] Recompute the inventory when Ruby or the Fola registry changes. Select the next three issues using application failures, measured cost and maintenance burden. Document the decision even when an experiment is dropped.
- [ ] Review public APIs for stability and publish versioning, deprecation
  and migration policies. Write the language specification around executable
  examples, including differences from Ruby.
- [ ] Verify the documentation site, add interactive tutorials and prepare
  walkthroughs, implementation articles and community support channels.
  Gate a 1.0 announcement on tested releases and published support limits.
  Choose follow-up work from reported application failures.

## Ruby 4.0 load-path inventory

The [Ruby 4.0 overview](https://docs.ruby-lang.org/en/4.0/standard_library_md.html)
was mapped to one representative path per entry. At this review the
[registry](src/vm/loading.zig) listed 12 of these 91 names. The other 79
may still have related constants, alternative names or files on a user's
load path. These counts measure registration only.

**Registered, API checks pending** — `socket`, `fileutils`, `net/http`, `securerandom`, `tempfile`, `time`, `tmpdir`, `uri`, `date`, `json`, `pathname`, `pstore`.

| Unregistered paths by distribution | Names |
|---|---|
| Runtime libraries and extensions | `mkmf`, `rbconfig`, `rubygems`, `coverage`, `monitor`, `objspace`, `pty`, `ripper` |
| Default gems | `bundler`, `delegate`, `did_you_mean`, `English`, `erb`, `error_highlight`, `find`, `forwardable`, `ipaddr`, `optparse`, `open3`, `open-uri`, `pp`, `prettyprint`, `prism`, `resolv`, `shellwords`, `singleton`, `timeout`, `tsort`, `un`, `yaml`, `weakref`, `digest`, `etc`, `fcntl`, `io/console`, `io/nonblock`, `io/wait`, `openssl`, `psych`, `stringio`, `strscan`, `zlib` |
| Bundled gems | `minitest`, `power_assert`, `rake`, `test/unit`, `rexml/document`, `rss`, `net/ftp`, `net/imap`, `net/pop`, `net/smtp`, `matrix`, `prime`, `rbs`, `typeprof`, `debug`, `racc/parser`, `mutex_m`, `getoptlong`, `base64`, `bigdecimal`, `observer`, `abbrev`, `resolv-replace`, `rinda/rinda`, `drb/drb`, `nkf`, `syslog`, `csv`, `ostruct`, `benchmark`, `logger`, `win32ole`, `reline`, `readline`, `fiddle` |
| Tools | `irb`, `rdoc` |
