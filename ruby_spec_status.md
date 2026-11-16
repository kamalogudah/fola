# ruby/spec status

How much of [ruby/spec](https://github.com/ruby/spec) fola runs. For how to run
it yourself, see [Running ruby/spec](README.md#running-rubyspec) and
[docs/ruby-spec.md](docs/ruby-spec.md).

> **Snapshot.** Produced by `scripts/rubyspec.py` over `core/` and `language/`
> on 2026-11-16 with 8 jobs. Two shim fixes landed after this run (MSpec's
> per-example `@method`/`@object` setup, and syntax-error messages in the
> report) and a final re-run was cut short by memory pressure, so treat these
> numbers as a slightly pessimistic baseline. Library specs (`library/`) have
> not been run.

## Summary

| | files |
|---|---:|
| Total | 2237 |
| Pass (every example passes) | 80 |
| Partial (loads, some examples fail) | 1301 |
| Load error (syntax or a missing top-level name) | 793 |
| Crash (the interpreter died) | 55 |
| Timeout (over 20 s) | 8 |

Files that load: **1381/2237** (61.7%).
Examples in those files: **1207 pass of 8844** (13.6%), 658 failed
an expectation, 6979 raised. Examples in files that did not load are not
counted, so the true pass rate over all of ruby/spec is lower.

"failed" means an expectation was not met; "errored" means something else was
raised, usually a method, constant or syntax fola doesn't have yet.

## Passing

The 80 spec files that pass completely:

- **core/array** (4): `empty_spec.rb`, `frozen_spec.rb`, `pack/percent_spec.rb`, `size_spec.rb`
- **core/binding** (1): `local_variables_spec.rb`
- **core/conditionvariable** (1): `broadcast_spec.rb`
- **core/dir** (1): `chroot_spec.rb`
- **core/env** (1): `to_s_spec.rb`
- **core/exception** (1): `standard_error_spec.rb`
- **core/false** (3): `case_compare_spec.rb`, `dup_spec.rb`, `to_s_spec.rb`
- **core/fiber** (1): `yield_spec.rb`
- **core/file** (6): `lchmod_spec.rb`, `link_spec.rb`, `lutime_spec.rb`, `mkfifo_spec.rb`, `readlink_spec.rb`, `stat/nlink_spec.rb`
- **core/float** (3): `dup_spec.rb`, `to_f_spec.rb`, `zero_spec.rb`
- **core/hash** (3): `clone_spec.rb`, `to_a_spec.rb`, `values_spec.rb`
- **core/integer** (4): `even_spec.rb`, `odd_spec.rb`, `succ_spec.rb`, `times_spec.rb`
- **core/kernel** (8): `match_spec.rb`, `nil_spec.rb`, `taint_spec.rb`, `tainted_spec.rb`, `trust_spec.rb`, `untaint_spec.rb`, `untrust_spec.rb`, `untrusted_spec.rb`
- **core/mutex** (4): `locked_spec.rb`, `owned_spec.rb`, `try_lock_spec.rb`, `unlock_spec.rb`
- **core/nil** (8): `case_compare_spec.rb`, `dup_spec.rb`, `inspect_spec.rb`, `nil_spec.rb`, `to_a_spec.rb`, `to_f_spec.rb`, `to_i_spec.rb`, `to_s_spec.rb`
- **core/process** (7): `getpgid_spec.rb`, `getpriority_spec.rb`, `maxgroups_spec.rb`, `pid_spec.rb`, `ppid_spec.rb`, `setsid_spec.rb`, `status/pid_spec.rb`
- **core/rational** (1): `to_s_spec.rb`
- **core/refinement** (2): `include_spec.rb`, `prepend_spec.rb`
- **core/regexp** (1): `equal_value_spec.rb`
- **core/symbol** (4): `dup_spec.rb`, `equal_value_spec.rb`, `length_spec.rb`, `to_sym_spec.rb`
- **core/threadgroup** (1): `add_spec.rb`
- **core/time** (6): `asctime_spec.rb`, `iso8601_spec.rb`, `sec_spec.rb`, `to_a_spec.rb`, `to_f_spec.rb`, `to_i_spec.rb`
- **core/true** (3): `case_compare_spec.rb`, `dup_spec.rb`, `to_s_spec.rb`
- **language** (6): `and_spec.rb`, `comment_spec.rb`, `loop_spec.rb`, `retry_spec.rb`, `unless_spec.rb`, `until_spec.rb`

A passing file can include examples that pass for lack of anything to check:
the version and platform guards currently run every guarded block, and a few
specs only assert that something does not raise.

Closest to passing (partial files, at least 5 examples):

- `core/matchdata/end_spec.rb`: 14/15
- `language/regexp/character_classes_spec.rb`: 105/113
- `core/proc/equal_value_spec.rb`: 9/10
- `language/while_spec.rb`: 33/37
- `core/array/at_spec.rb`: 7/8
- `core/array/take_spec.rb`: 6/7
- `language/regexp/anchors_spec.rb`: 12/14
- `core/fiber/alive_spec.rb`: 5/6
- `core/regexp/case_compare_spec.rb`: 5/6
- `core/time/eql_spec.rb`: 5/6
- `core/integer/lcm_spec.rb`: 9/11
- `core/string/to_f_spec.rb`: 17/21
- `core/array/clear_spec.rb`: 4/5
- `core/file/extname_spec.rb`: 8/10
- `core/float/negative_spec.rb`: 4/5

## Pending

### Why files don't load

-   486  InvalidSource
-   275  mspec helper missing: instance_variable_set
-    21  Segmentation fault at address 0x2000001d2
-    14  NoMethodError: undefined method '_' for main
-     6  TypeMismatch
-     5  no output
-     4  runner Thrown
-     3  runner OutOfMemory
-     3  Segmentation fault at address 0x20000251a
-     2  Segmentation fault at address 0x20000012f
-     2  Segmentation fault at address 0x20000078e
-     1  thread 190204 panic: switch on corrupt value
-     1  thread 190320 panic: reached unreachable code
-     1  Segmentation fault at address 0x20000055f
-     1  NoMethodError: undefined method '_' for an instance of Dir
-     1  Segmentation fault at address 0x20000070e
-     1  Segmentation fault at address 0x2000007d2
-     1  Segmentation fault at address 0x20000491a
-     1  General protection exception (no address available)
-     1  runner UnsupportedNode
-     1  Segmentation fault at address 0x20000163e
-     1  Segmentation fault at address 0x200000359
-     1  UnsupportedNode
-     1  Segmentation fault at address 0x200001bee
-     1  Segmentation fault at address 0x200000234
-     1  Segmentation fault at address 0x200000a42
-     1  NoMethodError: undefined method '_' for module Process
-     1  Segmentation fault at address 0x200000e3a
-     1  Segmentation fault at address 0x2000006cf
-     1  Segmentation fault at address 0x2000015a8

`InvalidSource` is a syntax error in the spec file or a fixture it requires
(unsupported Ruby syntax in the translator, for example a splat in call
arguments). The runner now includes the message, so the next run will name the
syntax. `mspec helper missing: instance_variable_set` was a shim bug, fixed
after this run. The segmentation faults are interpreter bugs; the one traced is
a null dereference in the translator on keyword-hash arguments.

### Why examples fail

-  2209  NameError: uninitialized constant _
-   677  NoMethodError: undefined method '_' for an instance of String
-   482  NoMethodError: undefined method '_' for nil
-   333  TypeError: type mismatch
-   326  mspec helper missing: mock
-   282  mspec helper missing: tmp
-   227  mspec helper missing: Integer
-   165  mspec helper missing: rm_r
-   140  ArgumentError: wrong number of arguments
-   131  NoMethodError: undefined method '_' for an instance of Array
-   116  NoMethodError: undefined method '_' for an instance of Class
-   112  NoMethodError: undefined method '_' for an instance of Hash
-   102  NoMethodError: undefined method '_' for an instance of Object
-    89  ZeroDivisionError: divided by 0
-    88  LocalJumpError: no block given (yield)
-    83  NoMethodError: undefined method '_' for an instance of Integer
-    82  NoMethodError: undefined method '_' for an instance of Symbol
-    77  NoMethodError: undefined method '_' for an instance of Proc
-    76  NoMethodError: undefined method '_' for an instance of MatchData
-    66  NoMethodError: undefined method '_' for module Process
-    53  NoMethodError: undefined method '_' for an instance of Regexp
-    52  NoMethodError: undefined method '_' for class IO
-    49  Expected ArgumentError but got NoMethodError: undefined method '_' for an instance of String
-    46  NoMethodError: undefined method '_' for class Fiber
-    45  NoMethodError: undefined method '_' for class File
-    42  NoMethodError: undefined method '_' for class Regexp
-    39  NoMethodError: undefined method '_' for an instance of Float
-    38  mspec helper missing: ruby_exe
-    33  mspec helper missing: mock_numeric
-    33  NoMethodError: undefined method '_' for an instance of Enumerator

`NameError: uninitialized constant` is the biggest single cause: most spec
files need `fixtures/classes`, which fails to load while `Range` and other
core constants are missing. The `mspec helper missing` lines (`mock`, `tmp`,
`rm_r`, `Integer`, `ruby_exe`, `mock_numeric`) are gaps in the shim, not in
fola.

### Language gaps found

- Splat in call arguments (`foo(*args)`).
- Integer literals above 32 bits (`9223372036854775807`); `2 ** 63` works.
- Built-in classes don't take new methods: reopening `Object`, `Kernel`,
  `Array` or `Integer` has no effect on built-in values.
- No `method_missing`, `Class.new`, `Proc#lambda?`, `Class#to_s`/`#inspect`,
  `Array#+`/`#-`/`#*`/`#concat`, `String#[]` with a range.
- `defined?` is not supported.
- `Range` is not defined as a constant.

### Timeouts

- `core/array/product_spec.rb`
- `core/conditionvariable/signal_spec.rb`
- `core/conditionvariable/wait_spec.rb`
- `core/env/element_set_spec.rb`
- `core/env/inspect_spec.rb`
- `core/file/join_spec.rb`
- `core/threadgroup/enclose_spec.rb`
- `core/threadgroup/list_spec.rb`

### Shim gaps

Not yet in `src/mspec/shim.rb`: mocks (`mock`, `should_receive`),
`before(:all)`, `complain`/`output` matchers, `ruby_exe`, tmp-file helpers
(`tmp`, `touch`, `rm_r`), `be_computed_by`, and real version/platform guards
(every guarded block currently runs).

## By area

Files / files that load / files passing completely / examples passed of run.

| area | files | loaded | passing files | examples |
|---|---:|---:|---:|---:|
| core/argf | 35 | 7 | 0 | 0/8 |
| core/array | 132 | 62 | 4 | 164/505 |
| core/basicobject | 14 | 7 | 0 | 0/25 |
| core/binding | 12 | 6 | 1 | 25/37 |
| core/builtin_constants | 1 | 1 | 0 | 0/27 |
| core/class | 8 | 1 | 0 | 0/3 |
| core/comparable | 7 | 6 | 0 | 1/28 |
| core/complex | 43 | 37 | 0 | 2/124 |
| core/conditionvariable | 4 | 2 | 1 | 1/2 |
| core/data | 13 | 9 | 0 | 0/43 |
| core/dir | 34 | 19 | 1 | 3/155 |
| core/encoding | 45 | 43 | 0 | 0/635 |
| core/enumerable | 61 | 34 | 0 | 7/250 |
| core/enumerator | 73 | 50 | 0 | 5/189 |
| core/env | 45 | 39 | 1 | 34/158 |
| core/exception | 39 | 16 | 1 | 14/68 |
| core/false | 9 | 8 | 3 | 6/12 |
| core/fiber | 15 | 9 | 1 | 13/73 |
| core/file | 111 | 51 | 6 | 17/359 |
| core/filetest | 25 | 7 | 0 | 1/8 |
| core/float | 50 | 34 | 3 | 48/156 |
| core/gc | 18 | 18 | 0 | 0/49 |
| core/hash | 69 | 45 | 3 | 21/224 |
| core/integer | 70 | 37 | 4 | 78/266 |
| core/io | 109 | 71 | 0 | 0/995 |
| core/kernel | 118 | 64 | 8 | 44/594 |
| core/main | 7 | 5 | 0 | 2/28 |
| core/marshal | 6 | 4 | 0 | 6/21 |
| core/matchdata | 30 | 24 | 0 | 31/130 |
| core/math | 29 | 26 | 0 | 74/205 |
| core/method | 27 | 16 | 0 | 0/37 |
| core/module | 86 | 49 | 0 | 61/345 |
| core/mutex | 7 | 5 | 4 | 14/28 |
| core/nil | 18 | 17 | 8 | 13/26 |
| core/numeric | 46 | 40 | 0 | 11/101 |
| core/objectspace | 29 | 22 | 0 | 0/81 |
| core/proc | 26 | 16 | 0 | 12/111 |
| core/process | 92 | 74 | 7 | 6/147 |
| core/queue | 15 | 6 | 0 | 1/13 |
| core/random | 10 | 7 | 0 | 10/33 |
| core/range | 35 | 10 | 0 | 0/30 |
| core/rational | 32 | 23 | 1 | 4/83 |
| core/refinement | 8 | 7 | 2 | 5/10 |
| core/regexp | 24 | 22 | 1 | 18/148 |
| core/ruby | 1 | 1 | 0 | 0/2 |
| core/set | 57 | 52 | 0 | 0/153 |
| core/signal | 3 | 2 | 0 | 6/9 |
| core/sizedqueue | 16 | 5 | 0 | 0/9 |
| core/string | 151 | 87 | 0 | 111/1178 |
| core/struct | 30 | 14 | 0 | 0/56 |
| core/symbol | 29 | 26 | 4 | 17/140 |
| core/systemexit | 2 | 2 | 0 | 0/6 |
| core/thread | 55 | 18 | 0 | 8/67 |
| core/threadgroup | 5 | 3 | 1 | 0/4 |
| core/time | 66 | 53 | 6 | 53/163 |
| core/tracepoint | 20 | 14 | 0 | 0/29 |
| core/true | 9 | 8 | 3 | 6/12 |
| core/unboundmethod | 21 | 13 | 0 | 0/25 |
| core/warning | 5 | 5 | 0 | 0/27 |
| language | 67 | 18 | 6 | 130/255 |
| language/predefined | 2 | 0 | 0 | 0/0 |
| language/regexp | 11 | 4 | 0 | 124/139 |
