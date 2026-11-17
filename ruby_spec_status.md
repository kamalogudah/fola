# ruby/spec status

How much of [ruby/spec](https://github.com/ruby/spec) fola runs. For how to run
it yourself, see [Running ruby/spec](README.md#running-rubyspec) and
[docs/ruby-spec.md](docs/ruby-spec.md).

> **Snapshot.** Produced by `scripts/rubyspec.py` over `core/` and `language/`
> on 2026-11-16 with 3 jobs, after the MSpec per-example `@method`/`@object`
> setup fix and the syntax-error messages in the report. Library specs
> (`library/`) have not been run.

## Summary

| | files |
|---|---:|
| Total | 2237 |
| Pass (every example passes) | 81 |
| Partial (loads, some examples fail) | 1572 |
| Load error (syntax or a missing top-level name) | 518 |
| Crash (the interpreter died) | 58 |
| Timeout (over 20 s) | 8 |

Files that load: **1653/2237** (73.9%).
Examples in those files: **1489 pass of 12325** (12.1%), 990 failed
an expectation, 9846 raised. Examples in files that did not load are not
counted, so the true pass rate over all of ruby/spec is lower. The pass rate
fell slightly against the previous snapshot (13.6%) only because 272 more files
now load and their examples count.

"failed" means an expectation was not met; "errored" means something else was
raised, usually a method, constant or syntax fola doesn't have yet.

## Passing

The 81 spec files that pass completely:

- **core/array** (4): `empty_spec.rb`, `frozen_spec.rb`, `pack/percent_spec.rb`, `size_spec.rb`
- **core/binding** (1): `local_variables_spec.rb`
- **core/conditionvariable** (1): `broadcast_spec.rb`
- **core/dir** (1): `chroot_spec.rb`
- **core/env** (1): `to_s_spec.rb`
- **core/exception** (2): `new_spec.rb`, `standard_error_spec.rb`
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
- `core/proc/equal_value_spec.rb`: 9/10
- `core/array/at_spec.rb`: 7/8
- `core/array/take_spec.rb`: 6/7
- `core/fiber/alive_spec.rb`: 5/6
- `core/regexp/case_compare_spec.rb`: 5/6
- `core/time/eql_spec.rb`: 5/6
- `core/array/clear_spec.rb`: 4/5
- `core/float/negative_spec.rb`: 4/5
- `core/float/positive_spec.rb`: 4/5
- `core/random/seed_spec.rb`: 4/5
- `language/redo_spec.rb`: 4/5
- `language/regexp/anchors_spec.rb`: 12/14
- `core/integer/lcm_spec.rb`: 9/11
- `core/file/extname_spec.rb`: 8/10

## Pending

### Why files don't load

-   111  SyntaxError: singleton method receiver must be self
-    99  SyntaxError: unsupported Ruby syntax: PM_SOURCE_FILE_NODE
-    55  SyntaxError: integer literal too large to represent
-    45  Segmentation fault in translateNode (compiler/translator.zig)
-    41  SyntaxError: unsupported Ruby syntax: PM_SPLAT_NODE
-    31  SyntaxError: unsupported Ruby syntax: PM_SINGLETON_CLASS_NODE
-    30  SyntaxError: beginless and endless ranges are unsupported
-    16  SyntaxError: unsupported Ruby syntax: PM_INTERPOLATED_REGULAR_EXPRESSION_NODE
-    16  SyntaxError: unsupported Ruby syntax: PM_SOURCE_LINE_NODE
-    14  NoMethodError: undefined method '_' for main
-    14  SyntaxError: unsupported Ruby syntax: PM_CONSTANT_PATH_WRITE_NODE
-    13  SyntaxError: unsupported Ruby syntax: PM_DEFINED_NODE
-     7  SyntaxError: unsupported Ruby syntax: PM_X_STRING_NODE
-     6  TypeMismatch
-     6  SyntaxError: unsupported Ruby syntax: PM_INTERPOLATED_X_STRING_NODE
-     6  SyntaxError: unsupported Ruby syntax: PM_RESCUE_MODIFIER_NODE
-     6  no output
-     6  SyntaxError: unsupported Ruby syntax: PM_ALIAS_METHOD_NODE
-     5  SyntaxError: unsupported Ruby syntax: PM_NUMBERED_REFERENCE_READ_NODE
-     5  SyntaxError: unsupported Ruby syntax: PM_BACK_REFERENCE_READ_NODE
-     4  SyntaxError: unsupported Ruby syntax: PM_IMAGINARY_NODE
-     4  SyntaxError: unsupported Ruby syntax: PM_RATIONAL_NODE
-     4  runner Thrown
-     4  SyntaxError: unsupported Ruby syntax: PM_INTERPOLATED_SYMBOL_NODE
-     3  runner OutOfMemory

Syntax messages come straight from the translator. The segmentation faults are
in `translateNode` (`compiler/translator.zig`); one traced cause is a null
dereference on keyword-hash arguments.

### Why examples fail

-  2535  NameError: uninitialized constant _
-  1095  NoMethodError: undefined method '_' for an instance of String
-   613  NoMethodError: undefined method '_' for nil
-   593  mspec helper missing: tmp
-   501  TypeError: type mismatch
-   487  mspec helper missing: mock
-   413  mspec helper missing: rm_r
-   303  mspec helper missing: pack_format
-   271  ArgumentError: wrong number of arguments
-   227  mspec helper missing: Integer
-   202  NoMethodError: undefined method '_' for an instance of Array
-   150  NoMethodError: undefined method '_' for module ArraySpecs
-   139  NoMethodError: undefined method '_' for an instance of Hash
-   136  NoMethodError: undefined method '_' for an instance of Object
-   128  ZeroDivisionError: divided by 0
-   125  NoMethodError: undefined method '_' for an instance of Class
-   112  mspec helper missing: be_computed_by
-   107  LocalJumpError: no block given (yield)
-   106  NoMethodError: undefined method '_' for an instance of Integer
-   101  Expected ArgumentError but got NoMethodError: undefined method '_' for an instance of String
-    90  NoMethodError: undefined method '_' for an instance of Symbol
-    81  NoMethodError: undefined method '_' for an instance of Proc
-    76  NoMethodError: undefined method '_' for an instance of MatchData
-    69  NoMethodError: undefined method '_' for class IO
-    66  NoMethodError: undefined method '_' for module Process

`NameError: uninitialized constant` is the biggest single cause: most spec
files need `fixtures/classes`, which fails to load while `Range` and other
core constants are missing. The `mspec helper missing` lines (`mock`, `tmp`,
`rm_r`, `pack_format`, `Integer`, `be_computed_by`) are gaps in the shim, not
in fola.

### Language gaps found

- `__FILE__` / `__LINE__`, `def obj.meth` (receiver other than `self`),
  `class << self`, beginless/endless ranges, `A::B = value`, `defined?`,
  rescue modifier, `alias` methods, numbered/back references (`$1`, `$~`),
  imaginary/rational literals, backtick strings, interpolated regexp/symbol.
- Splat in call arguments (`foo(*args)`).
- Integer literals above 32 bits (`9223372036854775807`); `2 ** 63` works.
- Built-in classes don't take new methods: reopening `Object`, `Kernel`,
  `Array` or `Integer` has no effect on built-in values.
- No `method_missing`, `Class.new`, `Proc#lambda?`, `Class#to_s`/`#inspect`,
  `Array#+`/`#-`/`#*`/`#concat`, `String#[]` with a range.
- `Range` is not defined as a constant.

### Timeouts

- `core/array/intersection_spec.rb`
- `core/array/product_spec.rb`
- `core/conditionvariable/signal_spec.rb`
- `core/conditionvariable/wait_spec.rb`
- `core/env/element_set_spec.rb`
- `core/file/join_spec.rb`
- `core/threadgroup/enclose_spec.rb`
- `core/threadgroup/list_spec.rb`

### Shim gaps

Not yet in `src/mspec/shim.rb`: mocks (`mock`, `should_receive`),
`before(:all)`, `complain`/`output` matchers, `ruby_exe`, tmp-file helpers
(`tmp`, `touch`, `rm_r`), `pack_format`, `be_computed_by`, and real
version/platform guards (every guarded block currently runs).

## By area

Files / files that load / files passing completely / examples passed of run.

| area | files | loaded | passing files | examples |
|---|---:|---:|---:|---:|
| core/argf | 35 | 7 | 0 | 0/8 |
| core/array | 132 | 101 | 4 | 227/1396 |
| core/basicobject | 14 | 7 | 0 | 0/25 |
| core/binding | 12 | 8 | 1 | 27/48 |
| core/builtin_constants | 1 | 1 | 0 | 0/27 |
| core/class | 8 | 1 | 0 | 0/3 |
| core/comparable | 7 | 6 | 0 | 1/28 |
| core/complex | 43 | 37 | 0 | 2/124 |
| core/conditionvariable | 4 | 2 | 1 | 1/2 |
| core/data | 13 | 9 | 0 | 0/43 |
| core/dir | 34 | 25 | 1 | 87/384 |
| core/encoding | 45 | 43 | 0 | 0/635 |
| core/enumerable | 61 | 39 | 0 | 7/294 |
| core/enumerator | 73 | 58 | 0 | 7/269 |
| core/env | 45 | 43 | 1 | 53/205 |
| core/exception | 39 | 19 | 2 | 18/93 |
| core/false | 9 | 8 | 3 | 6/12 |
| core/fiber | 15 | 10 | 1 | 13/86 |
| core/file | 111 | 93 | 6 | 21/714 |
| core/filetest | 25 | 25 | 0 | 5/159 |
| core/float | 50 | 41 | 3 | 52/185 |
| core/gc | 18 | 18 | 0 | 0/49 |
| core/hash | 69 | 56 | 3 | 38/328 |
| core/integer | 70 | 46 | 4 | 87/317 |
| core/io | 109 | 81 | 0 | 0/1218 |
| core/kernel | 118 | 72 | 8 | 51/756 |
| core/main | 7 | 5 | 0 | 2/28 |
| core/marshal | 6 | 4 | 0 | 6/21 |
| core/matchdata | 30 | 24 | 0 | 31/130 |
| core/math | 29 | 27 | 0 | 74/222 |
| core/method | 27 | 18 | 0 | 0/45 |
| core/module | 86 | 52 | 0 | 61/348 |
| core/mutex | 7 | 5 | 4 | 14/28 |
| core/nil | 18 | 17 | 8 | 13/26 |
| core/numeric | 46 | 40 | 0 | 11/101 |
| core/objectspace | 29 | 27 | 0 | 0/89 |
| core/proc | 26 | 16 | 0 | 12/111 |
| core/process | 92 | 75 | 7 | 6/153 |
| core/queue | 15 | 15 | 0 | 2/49 |
| core/random | 10 | 10 | 0 | 27/87 |
| core/range | 35 | 14 | 0 | 8/51 |
| core/rational | 32 | 27 | 1 | 4/110 |
| core/refinement | 8 | 7 | 2 | 5/10 |
| core/regexp | 24 | 23 | 1 | 29/175 |
| core/ruby | 1 | 1 | 0 | 0/2 |
| core/set | 57 | 52 | 0 | 0/153 |
| core/signal | 3 | 2 | 0 | 6/9 |
| core/sizedqueue | 16 | 15 | 0 | 2/62 |
| core/string | 151 | 124 | 0 | 130/1896 |
| core/struct | 30 | 25 | 0 | 0/99 |
| core/symbol | 29 | 27 | 4 | 17/150 |
| core/systemexit | 2 | 2 | 0 | 0/6 |
| core/thread | 55 | 18 | 0 | 8/67 |
| core/threadgroup | 5 | 3 | 1 | 0/4 |
| core/time | 66 | 56 | 6 | 57/173 |
| core/tracepoint | 20 | 14 | 0 | 0/29 |
| core/true | 9 | 8 | 3 | 6/12 |
| core/unboundmethod | 21 | 16 | 0 | 0/42 |
| core/warning | 5 | 5 | 0 | 0/27 |
| language | 67 | 19 | 6 | 131/263 |
| language/predefined | 2 | 0 | 0 | 0/0 |
| language/regexp | 11 | 4 | 0 | 124/139 |

