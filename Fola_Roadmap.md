# Fola roadmap for runtime performance and Ruby compatibility

**Decision for the next sprint** — Establish a current CRuby comparison and repair the CSV/YAML loading contract. Start these independently. Use measured dispatch counts to choose the first VM change. Defer a JIT and a collector rewrite until the results identify a bottleneck they can address.

Reviewed 14 December 2026 against [b35efadb](https://github.com/kamalogudah/fola/commit/b35efadb393b2a4b4be5698bebfd05d25e922af2). This is a proposed 12-week iteration on the [original project plan](fola_plan.md). Checkboxes represent pending work. The historical data below comes from the repository. This review added no runtime measurements.

[Work queue](#work-queue) · [Evidence](#evidence) · [Benchmark protocol](#benchmark-protocol) · [VM experiments](#vm-experiments) · [Compatibility](#compatibility) · [AOT](#ahead-of-time-compilation) · [Inventory](#ruby-40-load-path-inventory)

## Work queue

Open one change per independently testable outcome. Add the owner, issue or PR, tested commit and evidence link to the corresponding item when work starts. Weeks indicate sequencing and can move after the baseline.

| Window | Item | Depends on | Deliverable and exit test |
|---|---|---|---|
| 1–2 | P0.1 Baseline | Release build | Save raw samples, versions, engine selection, correct results and failure reasons for every benchmark. |
| 1–2 | P0.2 Library loading | Independent | Add CSV and YAML loader fixtures for both engines, correct registration and align documentation. |
| 1–2 | P0.3 Dispatch counters | Independent | Report the ten most frequent bridged calls and the cost of callbacks on representative programs. |
| 3–4 | P1.1 Shared methods | P0.1, P0.3 | Move one measured hot method, verify parity and publish the before/after comparison. |
| 3–4 | P1.2 Compatibility tests | P0.2 | Record Ruby, VM and evaluator results separately for the 12 listed paths plus CSV and YAML. |
| 5–6 | P1.3 Objects | P0.1, P0.3 | Isolate allocation, lookup and field costs. Land a guarded layout prototype only with evidence. |
| 5–6 | P1.4 Core semantics | P1.2 | Decide JSON key defaults and string mutation policy with migration examples. |
| 7–8 | P2.1 Dispatch | P1.1 | Measure cached misses, indexed caches and fused instructions in separate changes. |
| 7–8 | P2.2 Language coverage | P0.1 | Reduce whole-program fallback and update the syntax support table from fixtures. |
| 9–10 | P2.3 Memory | P1.1, P1.3 | Attribute allocation churn and pauses. Validate retention under sustained load. |
| 9–10 | P2.4 Application APIs | P1.2, P1.4 | Deliver the smallest tested StringIO and Digest surfaces needed by a real script. |
| 11–12 | P3 Release review | Completed work | Repeat baseline, review compatibility deltas, document remaining failures and choose the next cycle. |

### First three pull requests

- [ ] **P0.1** Extend [bench/run.sh](bench/run.sh) or add a companion runner under `bench/`. Keep existing flags working. Test a wrong first line with a correct last line, a nonzero exit, timeout, unavailable YJIT and strict VM rejection. Every failure must suppress the affected ratio.
- [ ] **P0.2** Add failing fixtures before editing [loading.zig](src/vm/loading.zig). Verify the first require, repeated require, `.rb` suffix, file shadowing and a real parse. Run both engines. Keep broader YAML API work separate.
- [ ] **P0.3** Add opt-in counters with a stable machine-readable format on stderr or a separate file. Record the reason for fallback. Confirm disabled counters leave stdout unchanged and quantify overhead with them off and on.

## Evidence

[November CLI measurements](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/bench/README.md) compared the tree walker with Ruby 4.0.0. The rows below use larger inputs. Ratios are elapsed Fola time divided by elapsed reference time. They are historical, with no fresh timings in this investigation.

| Workload | CRuby | YJIT | Fola tree | Tree / CRuby | Tree / YJIT |
|---|---:|---:|---:|---:|---:|
| 30M loop | 1.60 s | 1.49 s | 12.06 s | 7.54× | 8.09× |
| 3M object iterations | 1.24 s | 0.74 s | 7.71 s | 6.22× | 10.42× |
| fib(32) | 0.64 s | 0.18 s | 3.48 s | 5.44× | 19.33× |

[VM results](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/docs/benchmarks.md) show 49.79–53.29× gains against the tree walker on four recursive tests. Those exclude frontend costs and use different workloads. Dividing the two tables would produce a misleading estimate. The current [CLI](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/main.zig#L165-L172) tries bytecode first, can fall back for the whole program, and bypasses VM execution when profiling is requested. Use external sampling or instrument the VM directly.

| In-process benchmark | Tree walker | VM | Tree time / VM time |
|---|---:|---:|---:|
| factorial(20) × 100,000 | 16.902 s | 0.317 s | 53.29× |
| fibonacci(35) | 274.395 s | 5.511 s | 49.79× |
| Recursive function × 50,000 | 13.617 s | 0.256 s | 53.25× |
| Recursive method × 50,000 | 16.970 s | 0.332 s | 51.18× |

The [in-process suite](src/vm/bench_e2e.zig) also has object, block, string/array and long-running allocation workloads. Publish those results alongside recursion. The current VM versus CRuby and YJIT ratios remain unknown.

## Benchmark protocol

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
FOLA_ENGINE=vm bash bench/stdlib.sh -l
```

The shell suite provides a quick best-of-N check against the last output line. For a decision-grade comparison, implement P0.1 with these rules.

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

## VM experiments

The [architecture overview](docs/architecture.md) describes the frontend and runtime. Distinguish two kinds of fallback. Unsupported compilation can send the entire script to the evaluator. Within compiled code, [vm_bridge.zig](src/vm/vm_bridge.zig) can invoke evaluator methods that call back into the VM. Count each separately.

### P1.1 Shared built-ins and blocks

[Array append via the << operator](src/vm/vm.zig#L2826-L2842) already calls `list.append` in the VM. Use it as the direct control against `array.push(x)`. Confirm dispatch for each with counters before selecting a migration. [Array and Hash indexing](src/vm/vm.zig#L2103-L2125) also have direct cases.

The [bridge](src/vm/eval.zig#L29458-L29476) constructs a scope, argument names, local reads and an AST call node for already evaluated values. [blocks.fola](bench/blocks.fola) performs 200,000 appends before three outer collection calls. Count callbacks per element independently from bridge entries per collection. Time the empty block, a single traversal and the full chain.

- [ ] Rank candidates by inclusive time, allocations and call count. Trace the actual route for each before moving it into [shared built-ins](src/vm/builtins.zig) or [collection methods](src/vm/builtins/collections.zig).
- [ ] Candidate calls include Array `push`, `each`, `map`, `select`, `reduce`, Hash `each`, `fetch`, `merge`, `keys`, `values`, String `split`, `gsub`, `strip`, `include?`, Integer `times`, `upto`, `downto` and Range `each`, `map`, `select`. Remove any already served directly from the migration list.
- [ ] Preserve receiver identity, empty inputs, mutation, frozen receivers, enumerators without blocks, overridden methods, block argument binding, `break`, `next`, nonlocal returns and exceptions. Force collection during callbacks. Preserve intermediate arrays and observable side effects.
- [ ] Show the chosen path no longer crosses the bridge for supported cases. Keep a fallback for other argument types and compare with the original implementation.

### P1.3 Object storage

[Object fields](src/vm/value.zig#L181) use string-keyed maps. Split [objects.fola](bench/objects.fola) into allocation-only, repeated read/write and method-only variants. If field hashing dominates, prototype shapes. A Point created in a consistent order might store `@x` at slot 0 and `@y` at slot 1. Guard each cached slot with layout identity. Transition when fields appear in a different order and keep a dynamic map for irregular cases.

- [ ] Test unset fields, reflection, deletion and re-addition, inheritance, singleton methods, reopened classes and GC tracing. Measure retained layout metadata after many distinct field orders. Reject an unbounded cache.
- [ ] Report allocations per object, bytes retained, method calls per second and field accesses per second. Keep the simpler representation if benefits disappear in the mixed program.

### P2.1 Lookup and bytecode

- [ ] Avoid repeated cache misses. [callSharedBuiltin](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/vm/vm.zig#L1970-L1982) inserts or looks up a cache entry and removes it when no shared method exists, even before direct indexing. Try a cached miss per receiver kind that continues normal dispatch. Then test dense per-site cache slots for [method lookup](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/vm/vm.zig#L1073). Preserve method invalidation and test alternating receiver types. Use hash and sieve as controls.

- [ ] Reduce instructions per loop. The [compiler](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/compiler/compiler.zig#L2377) folds integer constants and the [VM](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/vm/vm.zig#L2679) specializes arithmetic. Count opcode pairs before fusing local increments or comparison and branch. Test overflow promotion, floats, operator overrides and source locations. Revisit [issue 228](https://github.com/kamalogudah/fola/issues/228) by individual feature. Keep AOT measurements separate from VM improvements.
- [ ] Compare a labelled switch with current dispatch only after measuring dispatch time. Track bytecode size, instructions executed, branch misses where available, compile latency and rollback path. Check disassembly, jump targets, stack depth, exception handlers and backtraces.

### P2.2 Syntax, fallback and documentation drift

- [ ] [Loop redo](src/compiler/compiler.zig#L1933) already has compilation support. [Block redo and splatted when](src/compiler/compiler.zig#L3315) have explicit rejection tests. Add bounded fixtures with side effects, nested handlers and `ensure`. Replace rejection tests only as each case gains parity.
- [ ] The translator handles [rescue modifiers](src/compiler/translator.zig#L259) and [singleton class bodies](src/compiler/translator.zig#L984) in some forms. Test method definitions, mixed bodies, block forwarding and failures end to end before revising README claims.
- [ ] Reconcile [stdlib benchmark comments](bench/stdlib.fola) with actual implementations. For example, [Array tally](src/vm/eval.zig#L14212) and [String scan](src/vm/eval.zig#L14999) have evaluator branches. Add cases for implemented forms. Produce a per-engine support table from test results and record unsupported syntax separately from missing methods.
- [ ] Verify thread, Fiber and Ractor support independently on each engine. Verify which engine ran when profiling, sandboxing or using FolaSpec. Record unsupported configurations explicitly.

### P2.3 Allocation and GC

- [ ] Measure allocated bytes and objects by type, live heap after collection, peak RSS, collection frequency, pause distribution and fraction of wall time in GC. Run fixed live-set and growing live-set controls.
- [ ] Remove temporary allocations first. Compare small object pools only after the profile identifies a high-volume allocation class. Verify cleanup on error, callbacks, stack relocation and native handles.
- [ ] Use the [stdlib memory check](bench/stdlib.sh) at N and 10N and the existing long-running benchmark. Investigate persistent growth after warm-up with a fixed live set. RSS alone cannot distinguish retained allocator pages from reachable objects.
- [ ] If pauses still dominate, write a separate generational GC proposal covering root enumeration, write barriers, old-to-young references, FFI and stress tests before implementation.

## Compatibility

- **Repair existing interfaces.** [CSV and YAML documentation](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/docs/stdlib/formats.md) promises require support. Both classes [exist](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/vm/eval.zig#L12316-L12317) but the loader omits both names. Test first require, repeated require, .rb suffix and load-path shadowing. Distinguish CSV parsing from streaming, headers and converters. YAML.parse handles a subset. Test safe_load separately.
- **Resolve silent differences.** [JSON defaults to symbols](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/vm/json.zig#L178) while [Ruby defaults to strings](https://docs.ruby-lang.org/en/4.0/JSON.html). Plan a documented transition or compatibility mode and test nested keys and explicit options. Verify SecureRandom against [Random::Secure](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/docs/crypto.md). Fola Marshal uses its own format and string assignment [discards the rebuilt buffer](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/vm/vm.zig#L2131-L2141). These last two are core compatibility issues outside the inventory.
- **Enable common applications.** Prioritize StringIO for IO consumers, Digest and Base64 for data handling, Logger and OptionParser for tooling, then BigDecimal for exact decimals, Zlib for compressed data and Open3 for subprocesses. Add ERB, StringScanner, IPAddr, Resolv and OpenSSL based on application demand. Design Timeout and Monitor around the runtime's concurrency model.
- **Track separate checks** for load name, constant, methods, return types, exceptions and edge cases. Run identical probes on CRuby, strict VM and tree walker. Missing bundled gems on the reference host should be marked unavailable. Keep platform-specific libraries separate.


### P1.2 and P1.4 Testable contracts

Run one fresh process per fixture and engine. Keep expected Ruby output, actual output, exception class and implementation revision. Compare nondeterministic results by type and invariant. Classify each case as passed, partial, missing, intentional difference with rationale, unavailable on the reference host or untested. Publish counts per category and the denominator. Two Fola engines agreeing with each other can still disagree with Ruby.

| Probe | Expected evidence |
|---|---|
| `require "csv"` twice, then `require "csv.rb"` in a clean Fola process | First load succeeds, subsequent loads return false, one loaded-feature entry. Test a shadowing file separately. |
| `CSV.parse` on quoted commas, quotes, CRLF and multiline fields | Compare rows and malformed-input errors. Track headers, converters and streaming individually. |
| `require "yaml"` and parse a nested mapping | Separate loader success, Fola parse output and Ruby `safe_load` behaviour. Define permitted types and alias handling before expanding deserialization. |
| `JSON.parse('{"a":1}')["a"]` | Ruby returns 1. Compare explicit true and false for `symbolize_names`, nested arrays and generation round trips. Audit Fola callers before changing defaults. |
| `SecureRandom.hex(8)` and `SecureRandom.uuid` | Check the public constant, lengths, format and error cases. Preserve existing `Random::Secure` callers. |
| `s = "a".dup`, `t = s`, then `s << "b"` | Compare both aliases and identity, then test indexed assignment, encoding and frozen receivers. Keep mutation decisions separate from concatenation benchmarks. |
| Marshal | Mark the Fola format explicitly. Test version identification, unknown input and local round trips. Require a separate interoperability decision before promising Ruby payload support. |

### Library backlog by use case

Prefer small Ruby-facing adapters when existing Fola APIs have matching semantics. Implement pure language modules where practical. Reserve Zig implementations for runtime primitives, system access and measured hot paths. Keep platform-specific dependencies optional.

| Stage | Libraries | First acceptance example and dependencies |
|---|---|---|
| A · IO and data | StringIO, Digest, Base64, BigDecimal | In-memory read, seek, rewind, EOF and encoding tests. Known SHA-256 vectors and strict Base64 round trips. Verify decimal arithmetic, rounding and precision without Float conversion. |
| A · CLI | Logger, OptionParser, Benchmark, OpenStruct | Capture filtered logs in StringIO, parse flags and remaining ARGV, use a monotonic clock and test missing attributes. |
| A · Formats and processes | Zlib, Open3, ERB, StringScanner | Round-trip compressed streams and reject bad data. Capture both output streams and process status without blocking. Check escaping, bindings and scanner positions. |
| B · Network | IPAddr, Resolv, OpenSSL, OpenURI, IO wait and nonblock | IPv4/IPv6 fixtures, loopback DNS, certificate validation failures, redirects, readiness and timeouts. Verify sandbox policy. Evaluate Dunga reuse only after API, dependency and portability review. |
| B · Protocols and time | Net::SMTP, Net::IMAP, Net::POP, Net::FTP, Timeout | Use local scripted peers with bounded waits and disconnects. Specify cancellation and cleanup before introducing asynchronous interruption. |
| C · Language support | Forwardable, Delegator, Singleton, Monitor, WeakRef, ObjectSpace extensions | Test argument forwarding, reentrancy, GC reachability and reflection. Gate runtime-specific details on documented support. |
| C · Tooling | Ripper, Prism API, Coverage, Rake, Minitest, RDoc, Fiddle, package tools | Parse a fixture, run a small task and test suite, generate docs and validate native handle lifetimes. Track source compatibility separately from tooling equivalents. |

Only the initial StringIO and Digest slices are proposed for this cycle. Use actual import failures from target applications to order the remaining work. Track the wider inventory below without promising all entries for version 1.0.

## Ahead-of-time compilation

Keep the evaluator as a behavioural reference, the VM as the default execution path and typed AOT as a separate track. The existing [folac entry point](src/folac_main.zig) delegates to the build CLI. A standalone executable alone does not demonstrate specialized machine code for user functions.

1. Define the supported subset and explicit rejection behaviour in [#263](https://github.com/kamalogudah/fola/issues/263). Document how typed inputs reach the compiler while annotation syntax remains incomplete.
2. Coordinate [Zig generation #264](https://github.com/kamalogudah/fola/issues/264) with the [runtime shim #261](https://github.com/kamalogudah/fola/issues/261). Share behavioural fixtures for values, errors, allocation and cleanup.
3. Validate [typed lowering #262](https://github.com/kamalogudah/fola/issues/262) against VM and evaluator outputs, including overflow, recursion and unsupported dynamic dispatch. Add [dependencies, IO and FFI #260](https://github.com/kamalogudah/fola/issues/260) behind explicit capability tests.
4. Reuse the measurement criteria from [#269](https://github.com/kamalogudah/fola/issues/269). Publish generation time, Zig compile time, executable size, cold launch, throughput, RSS and break-even invocation count. Compare only the common supported subset. Record host-native and WebAssembly results separately.

## Release checklist

- [ ] Run the existing [CI checks](.github/workflows/ci.yml) on supported hosts. For runtime changes run `zig build test`, `zig build test-parity` and `zig build test-vm-gc-stress`. Keep the Linux `zig build coverage` floor of 90% for the standard library and its modules. Use `zig build check-docs` for public APIs.
- [ ] Exercise native, WASI and browser builds for changed shared code. Test optional dependencies present and absent. Add a small end-to-end CLI and a JSON/HTTP application fixture with fixed inputs.
- [ ] Retain raw benchmark artifacts and failed cases. Show baseline and candidate commits, workload sizes, chosen engine and a rollback plan. Use dedicated hardware for scheduled comparisons.
- [ ] Review user-visible changes against [CONTRIBUTING.md](CONTRIBUTING.md). Update the reference, migration notes and changelog together. Coordinate documentation and release work with [#47](https://github.com/kamalogudah/fola/issues/47) and [#48](https://github.com/kamalogudah/fola/issues/48).
- [ ] Recompute the inventory when Ruby or the Fola registry changes. Select the next three issues using application failures, measured cost and maintenance burden. Document the decision even when an experiment is dropped.

## Ruby 4.0 load-path inventory

Mapped 91 entries from the [official overview](https://docs.ruby-lang.org/en/4.0/standard_library_md.html) to one representative path each, including bundled gems and tools. **12 listed, 79 absent** in [loading.zig](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/vm/loading.zig#L9). This is a static name comparison. Files on the load path, extensions, alternate names and preloaded constants can still supply functionality. A listed name establishes no API guarantee. See the [VM loader](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/vm/vm.zig#L2994-L3007) and [tree loader](https://github.com/kamalogudah/fola/blob/b35efadb393b2a4b4be5698bebfd05d25e922af2/src/vm/eval.zig#L9002-L9016).

| Ruby distribution | Representative path | Built-in list | Review note |
|---|---|---|---|
| Runtime libraries and extensions | `mkmf` | Absent | No matching built-in load path. |
| Runtime libraries and extensions | `rbconfig` | Absent | No matching built-in load path. |
| Runtime libraries and extensions | `rubygems` | Absent | Fola provides folagem. |
| Runtime libraries and extensions | `coverage` | Absent | No matching built-in load path. |
| Runtime libraries and extensions | `monitor` | Absent | No matching built-in load path. |
| Runtime libraries and extensions | `objspace` | Absent | No matching built-in load path. |
| Runtime libraries and extensions | `pty` | Absent | No matching built-in load path. |
| Runtime libraries and extensions | `ripper` | Absent | No matching built-in load path. |
| Runtime libraries and extensions | `socket` | Listed | Check API and behaviour. |
| Default gems | `bundler` | Absent | No matching built-in load path. |
| Default gems | `delegate` | Absent | No matching built-in load path. |
| Default gems | `did_you_mean` | Absent | No matching built-in load path. |
| Default gems | `English` | Absent | No matching built-in load path. |
| Default gems | `erb` | Absent | No matching built-in load path. |
| Default gems | `error_highlight` | Absent | No matching built-in load path. |
| Default gems | `fileutils` | Listed | Check API and behaviour. |
| Default gems | `find` | Absent | No matching built-in load path. |
| Default gems | `forwardable` | Absent | No matching built-in load path. |
| Default gems | `ipaddr` | Absent | No matching built-in load path. |
| Default gems | `optparse` | Absent | Fola::CLI offers related functionality. Check OptionParser#parse! and ARGV mutation. |
| Default gems | `net/http` | Listed | Check API and behaviour. |
| Default gems | `open3` | Absent | No matching built-in load path. |
| Default gems | `open-uri` | Absent | No matching built-in load path. |
| Default gems | `pp` | Absent | No matching built-in load path. |
| Default gems | `prettyprint` | Absent | No matching built-in load path. |
| Default gems | `prism` | Absent | Used internally by Fola. Probe the public Prism.parse interface. |
| Default gems | `resolv` | Absent | No matching built-in load path. |
| Default gems | `securerandom` | Listed | Random::Secure is documented. Verify SecureRandom.hex and uuid by their Ruby names. |
| Default gems | `shellwords` | Absent | No matching built-in load path. |
| Default gems | `singleton` | Absent | No matching built-in load path. |
| Default gems | `tempfile` | Listed | Check API and behaviour. |
| Default gems | `time` | Listed | Check API and behaviour. |
| Default gems | `timeout` | Absent | No matching built-in load path. |
| Default gems | `tmpdir` | Listed | Check API and behaviour. |
| Default gems | `tsort` | Absent | No matching built-in load path. |
| Default gems | `un` | Absent | No matching built-in load path. |
| Default gems | `uri` | Listed | Check API and behaviour. |
| Default gems | `yaml` | Absent | YAML.parse and generate cover a subset. Test safe_load and dump separately. |
| Default gems | `weakref` | Absent | No matching built-in load path. |
| Default gems | `date` | Listed | Check API and behaviour. |
| Default gems | `digest` | Absent | Fola::Crypto provides SHA-2. Test Digest::SHA256.hexdigest. |
| Default gems | `etc` | Absent | No matching built-in load path. |
| Default gems | `fcntl` | Absent | No matching built-in load path. |
| Default gems | `io/console` | Absent | No matching built-in load path. |
| Default gems | `io/nonblock` | Absent | No matching built-in load path. |
| Default gems | `io/wait` | Absent | No matching built-in load path. |
| Default gems | `json` | Listed | Fola defaults to symbol keys. Check both defaults and explicit options. |
| Default gems | `openssl` | Absent | HTTPS support does not establish a public OpenSSL API. |
| Default gems | `pathname` | Listed | Check API and behaviour. |
| Default gems | `psych` | Absent | YAML support alone does not provide Psych. |
| Default gems | `stringio` | Absent | No matching built-in load path. |
| Default gems | `strscan` | Absent | No matching built-in load path. |
| Default gems | `zlib` | Absent | No matching built-in load path. |
| Bundled gems | `minitest` | Absent | FolaSpec is a separate framework. |
| Bundled gems | `power_assert` | Absent | No matching built-in load path. |
| Bundled gems | `rake` | Absent | No matching built-in load path. |
| Bundled gems | `test/unit` | Absent | No matching built-in load path. |
| Bundled gems | `rexml/document` | Absent | No matching built-in load path. |
| Bundled gems | `rss` | Absent | No matching built-in load path. |
| Bundled gems | `net/ftp` | Absent | No matching built-in load path. |
| Bundled gems | `net/imap` | Absent | No matching built-in load path. |
| Bundled gems | `net/pop` | Absent | No matching built-in load path. |
| Bundled gems | `net/smtp` | Absent | No matching built-in load path. |
| Bundled gems | `matrix` | Absent | No matching built-in load path. |
| Bundled gems | `prime` | Absent | No matching built-in load path. |
| Bundled gems | `rbs` | Absent | No matching built-in load path. |
| Bundled gems | `typeprof` | Absent | No matching built-in load path. |
| Bundled gems | `debug` | Absent | No matching built-in load path. |
| Bundled gems | `racc/parser` | Absent | No matching built-in load path. |
| Bundled gems | `mutex_m` | Absent | No matching built-in load path. |
| Bundled gems | `getoptlong` | Absent | No matching built-in load path. |
| Bundled gems | `base64` | Absent | No matching built-in load path. |
| Bundled gems | `bigdecimal` | Absent | No matching built-in load path. |
| Bundled gems | `observer` | Absent | No matching built-in load path. |
| Bundled gems | `abbrev` | Absent | No matching built-in load path. |
| Bundled gems | `resolv-replace` | Absent | No matching built-in load path. |
| Bundled gems | `rinda/rinda` | Absent | No matching built-in load path. |
| Bundled gems | `drb/drb` | Absent | No matching built-in load path. |
| Bundled gems | `nkf` | Absent | No matching built-in load path. |
| Bundled gems | `syslog` | Absent | No matching built-in load path. |
| Bundled gems | `csv` | Absent | CSV.parse and generate exist. Add loader entry and test quoted multiline fields. |
| Bundled gems | `ostruct` | Absent | No matching built-in load path. |
| Bundled gems | `benchmark` | Absent | Profile is separate from Benchmark.realtime. |
| Bundled gems | `logger` | Absent | Fola::Logger has its own namespace. Check Logger.new and severity filtering. |
| Bundled gems | `pstore` | Listed | Check API and behaviour. |
| Bundled gems | `win32ole` | Absent | No matching built-in load path. |
| Bundled gems | `reline` | Absent | No matching built-in load path. |
| Bundled gems | `readline` | Absent | Build dependency. Check the language-level Readline API. |
| Bundled gems | `fiddle` | Absent | Fola provides FFI. Verify the Fiddle interface separately. |
| Tools | `irb` | Absent | Fola ships a REPL. |
| Tools | `rdoc` | Absent | Fola has documentation tooling. |
