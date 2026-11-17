# ruby/spec status

How much of [ruby/spec](https://github.com/ruby/spec) fola runs through its MSpec shim.

> **Snapshot.** Core/language and library rerun on 2026-11-17, each with 2 jobs. Raw per-file data was saved under `/tmp/rubyspec-core-language-rerun.json` and `/tmp/rubyspec-library-rerun.json`.

## Summary

### core/ and language/


Files: 2237  pass=81  partial=1572  loaderror=518  timeout=8  crash=58
Examples (files that loaded): 12325  passed=1489 (12.1%)  failed=990  errored=9846
Files that load: 1653/2237 (73.9%)  fully passing: 81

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

### By area (files / loaded / fully passing / examples passed of run)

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


The 486 syntax load errors are listed by exact syntax message, with every affected file, below. The remaining 32 load errors are non-syntax errors; crashes and timeouts are reported separately.

The shim change removed most of the previously reported missing `instance_variable_set` failures: 31 examples still mention that method, down from 275. These now appear as runtime method-resolution errors rather than missing MSpec helpers.

### library/


Files: 1527  pass=79  partial=703  loaderror=740  timeout=3  crash=2
Examples (files that loaded): 2716  passed=310 (11.4%)  failed=96  errored=2310
Files that load: 782/1527 (51.2%)  fully passing: 79

### Why files don't load

-   110  TypeMismatch
-    90  LoadError: cannot load such file -- matrix
-    59  LoadError: cannot load such file -- stringio
-    52  LoadError: cannot load such file -- win32ole
-    47  LoadError: cannot load such file -- bigdecimal
-    44  LoadError: cannot load such file -- strscan
-    42  LoadError: cannot load such file -- csv
-    33  SyntaxError: unsupported Ruby syntax: PM_RESCUE_MODIFIER_NODE
-    25  SyntaxError: unsupported Ruby syntax: PM_SOURCE_FILE_NODE
-    24  LoadError: cannot load such file -- zlib
-    13  LoadError: cannot load such file -- etc
-    13  LoadError: cannot load such file -- openssl
-    13  LoadError: cannot load such file -- ostruct
-    11  LoadError: cannot load such file -- erb
-    11  LoadError: cannot load such file -- open3
-    11  LoadError: cannot load such file -- prime
-    10  LoadError: cannot load such file -- digest
-    10  NoMethodError: undefined method '_' for main
-    10  LoadError: cannot load such file -- getoptlong
-     9  SyntaxError: unsupported Ruby syntax: PM_SPLAT_NODE
-     8  LoadError: cannot load such file -- coverage
-     7  SyntaxError: integer literal too large to represent
-     7  SyntaxError: unsupported Ruby syntax: PM_SINGLETON_CLASS_NODE
-     7  SyntaxError: unsupported Ruby syntax: PM_DEFINED_NODE
-     6  LoadError: cannot load such file -- base64

### Why examples fail

-   992  NameError: uninitialized constant _
-   384  NoMethodError: undefined method '_' for nil
-   182  LocalJumpError: no block given (yield)
-   119  NoMethodError: undefined method '_' for class Socket
-    99  TypeError: type mismatch
-    77  mspec helper missing: tmp
-    51  NoMethodError: undefined method '_' for an instance of Example
-    40  NoMethodError: undefined method '_' for class Net::HTTP
-    33  mspec helper missing: mock
-    31  NoMethodError: undefined method '_' for class BasicSocket
-    27  mspec helper missing: new_datetime
-    26  Expected SocketError but got NameError: uninitialized constant _
-    22  NoMethodError: undefined method '_' for an instance of MSpecOperator
-    20  NoMethodError: undefined method '_' for class Date
-    20  NoMethodError: undefined method '_' for an instance of Pathname
-    19  mspec helper missing: rm_r
-    17  ArgumentError: wrong number of arguments
-    14  NoMethodError: undefined method '_' for an instance of Integer
-    14  NoMethodError: undefined method '_' for an instance of TCPServer
-    13  Date::Error: invalid date
-    13  NoMethodError: undefined method '_' for an instance of Net::HTTP
-    11  NoMethodError: undefined method '_' for an instance of Socket
-    10  NoMethodError: undefined method '_' for an instance of Date
-     9  NoMethodError: undefined method '_' for module URI
-     8  Expected TypeError but got NameError: uninitialized constant _

### By area (files / loaded / fully passing / examples passed of run)

| area | files | loaded | passing files | examples |
|---|---:|---:|---:|---:|
| library/English | 2 | 0 | 0 | 0/0 |
| library/abbrev | 1 | 0 | 0 | 0/0 |
| library/base64 | 6 | 0 | 0 | 0/0 |
| library/bigdecimal | 59 | 1 | 0 | 0/1 |
| library/cgi | 88 | 0 | 0 | 0/0 |
| library/coverage | 13 | 0 | 0 | 0/0 |
| library/csv | 42 | 0 | 0 | 0/0 |
| library/date | 111 | 109 | 31 | 164/298 |
| library/datetime | 36 | 32 | 3 | 40/107 |
| library/delegate | 24 | 21 | 0 | 8/66 |
| library/digest | 68 | 56 | 0 | 0/113 |
| library/drb | 1 | 0 | 0 | 0/0 |
| library/erb | 13 | 0 | 0 | 0/0 |
| library/etc | 19 | 0 | 0 | 0/0 |
| library/expect | 1 | 1 | 1 | 0/0 |
| library/fiddle | 1 | 0 | 0 | 0/0 |
| library/find | 2 | 0 | 0 | 0/0 |
| library/getoptlong | 10 | 0 | 0 | 0/0 |
| library/io-wait | 3 | 1 | 0 | 0/10 |
| library/ipaddr | 6 | 0 | 0 | 0/0 |
| library/irb | 1 | 0 | 0 | 0/0 |
| library/logger | 14 | 13 | 0 | 0/108 |
| library/matrix | 97 | 3 | 0 | 0/10 |
| library/mkmf | 1 | 1 | 0 | 0/1 |
| library/monitor | 6 | 0 | 0 | 0/0 |
| library/net-ftp | 56 | 0 | 0 | 0/0 |
| library/net-http | 131 | 121 | 3 | 14/377 |
| library/objectspace | 7 | 0 | 0 | 0/0 |
| library/observer | 5 | 5 | 0 | 0/8 |
| library/open3 | 11 | 0 | 0 | 0/0 |
| library/openssl | 19 | 3 | 0 | 0/3 |
| library/openstruct | 13 | 0 | 0 | 0/0 |
| library/optionparser | 2 | 0 | 0 | 0/0 |
| library/pathname | 21 | 19 | 6 | 22/73 |
| library/pp | 1 | 0 | 0 | 0/0 |
| library/prime | 11 | 0 | 0 | 0/0 |
| library/random | 1 | 0 | 0 | 0/0 |
| library/rbconfig | 5 | 0 | 0 | 0/0 |
| library/readline | 25 | 25 | 5 | 0/46 |
| library/resolv | 4 | 0 | 0 | 0/0 |
| library/ripper | 2 | 0 | 0 | 0/0 |
| library/rubygems | 2 | 0 | 0 | 0/0 |
| library/securerandom | 5 | 4 | 0 | 0/16 |
| library/shellwords | 1 | 0 | 0 | 0/0 |
| library/singleton | 7 | 7 | 0 | 0/14 |
| library/socket | 188 | 168 | 5 | 13/909 |
| library/stringio | 64 | 29 | 0 | 0/250 |
| library/stringscanner | 44 | 0 | 0 | 0/0 |
| library/syslog | 20 | 20 | 20 | 0/0 |
| library/tempfile | 10 | 10 | 1 | 16/50 |
| library/thread | 2 | 2 | 0 | 0/2 |
| library/time | 6 | 6 | 0 | 0/7 |
| library/timeout | 2 | 0 | 0 | 0/0 |
| library/tmpdir | 2 | 1 | 1 | 1/1 |
| library/uri | 105 | 104 | 3 | 32/200 |
| library/weakref | 5 | 2 | 0 | 0/4 |
| library/win32ole | 74 | 17 | 0 | 0/41 |
| library/yaml | 9 | 1 | 0 | 0/1 |
| library/zlib | 42 | 0 | 0 | 0/0 |


The library suite has now been run for the first time. Missing Ruby standard libraries and unsupported syntax account for many of its load errors.

## Syntax load errors by message and affected files

Each entry lists the files to revisit after the corresponding translator or parser support changes.

### singleton method receiver must be self (111)

`core/array/clone_spec.rb`, `core/array/delete_spec.rb`, `core/array/dup_spec.rb`, `core/array/element_reference_spec.rb`, `core/array/element_set_spec.rb`, `core/array/fetch_spec.rb`, `core/array/fill_spec.rb`, `core/array/find_index_spec.rb`, `core/array/flatten_spec.rb`, `core/array/hash_spec.rb`, `core/array/include_spec.rb`, `core/array/multiply_spec.rb`, `core/array/rassoc_spec.rb`, `core/array/slice_spec.rb`, `core/array/uniq_spec.rb`, `core/array/values_at_spec.rb`, `core/array/zip_spec.rb`, `core/basicobject/equal_value_spec.rb`, `core/basicobject/singleton_method_added_spec.rb`, `core/basicobject/singleton_method_removed_spec.rb`, `core/basicobject/singleton_method_undefined_spec.rb`, `core/class/subclasses_spec.rb`, `core/data/with_spec.rb`, `core/enumerable/inject_spec.rb`, `core/enumerable/tally_spec.rb`, `core/enumerable/to_h_spec.rb`, `core/enumerable/uniq_spec.rb`, `core/enumerator/each_spec.rb`, `core/enumerator/lazy/initialize_spec.rb`, `core/enumerator/next_values_spec.rb`, `core/enumerator/peek_values_spec.rb`, `core/enumerator/product/each_spec.rb`, `core/enumerator/product/rewind_spec.rb`, `core/enumerator/product/size_spec.rb`, `core/exception/detailed_message_spec.rb`, `core/exception/dup_spec.rb`, `core/exception/frozen_error_spec.rb`, `core/exception/message_spec.rb`, `core/exception/no_method_error_spec.rb`, `core/exception/result_spec.rb`, `core/false/singleton_method_spec.rb`, `core/fiber/new_spec.rb`, `core/file/dirname_spec.rb`, `core/float/comparison_spec.rb`, `core/float/equal_value_spec.rb`, `core/hash/compare_by_identity_spec.rb`, `core/hash/constructor_spec.rb`, `core/hash/dig_spec.rb`, `core/hash/each_pair_spec.rb`, `core/hash/element_set_spec.rb`, `core/hash/merge_spec.rb`, `core/hash/rehash_spec.rb`, `core/hash/reject_spec.rb`, `core/hash/shift_spec.rb`, `core/io/puts_spec.rb`, `core/kernel/Complex_spec.rb`, `core/kernel/class_spec.rb`, `core/kernel/clone_spec.rb`, `core/kernel/dup_spec.rb`, `core/kernel/is_a_spec.rb`, `core/kernel/methods_spec.rb`, `core/kernel/open_spec.rb`, `core/kernel/singleton_method_spec.rb`, `core/kernel/sleep_spec.rb`, `core/matchdata/byteoffset_spec.rb`, `core/matchdata/offset_spec.rb`, `core/method/call_spec.rb`, `core/method/compose_spec.rb`, `core/method/curry_spec.rb`, `core/method/parameters_spec.rb`, `core/method/unbind_spec.rb`, `core/module/initialize_copy_spec.rb`, `core/module/instance_method_spec.rb`, `core/module/private_method_defined_spec.rb`, `core/module/protected_method_defined_spec.rb`, `core/module/public_method_defined_spec.rb`, `core/nil/singleton_method_spec.rb`, `core/numeric/singleton_method_added_spec.rb`, `core/objectspace/define_finalizer_spec.rb`, `core/proc/binding_spec.rb`, `core/proc/call_spec.rb`, `core/proc/clone_spec.rb`, `core/proc/compose_spec.rb`, `core/proc/dup_spec.rb`, `core/proc/refined_spec.rb`, `core/rational/to_r_spec.rb`, `core/set/compare_by_identity_spec.rb`, `core/set/include_spec.rb`, `core/string/byterindex_spec.rb`, `core/string/clone_spec.rb`, `core/string/comparison_spec.rb`, `core/string/dup_spec.rb`, `core/string/match_spec.rb`, `core/string/modulo_spec.rb`, `core/string/rindex_spec.rb`, `core/string/slice_spec.rb`, `core/string/upto_spec.rb`, `core/struct/dig_spec.rb`, `core/struct/to_s_spec.rb`, `core/time/comparison_spec.rb`, `core/time/getlocal_spec.rb`, `core/time/new_spec.rb`, `core/time/now_spec.rb`, `core/true/singleton_method_spec.rb`, `language/assignments_spec.rb`, `language/block_spec.rb`, `language/def_spec.rb`, `language/numbered_parameters_spec.rb`, `language/order_spec.rb`, `language/predefined_spec.rb`, `language/return_spec.rb`

### unsupported Ruby syntax: PM_SOURCE_FILE_NODE (99)

`core/argf/argv_spec.rb`, `core/argf/binmode_spec.rb`, `core/argf/close_spec.rb`, `core/argf/closed_spec.rb`, `core/argf/each_byte_spec.rb`, `core/argf/each_char_spec.rb`, `core/argf/each_codepoint_spec.rb`, `core/argf/each_line_spec.rb`, `core/argf/eof_spec.rb`, `core/argf/file_spec.rb`, `core/argf/filename_spec.rb`, `core/argf/fileno_spec.rb`, `core/argf/getc_spec.rb`, `core/argf/gets_spec.rb`, `core/argf/lineno_spec.rb`, `core/argf/pos_spec.rb`, `core/argf/read_nonblock_spec.rb`, `core/argf/read_spec.rb`, `core/argf/readchar_spec.rb`, `core/argf/readline_spec.rb`, `core/argf/readlines_spec.rb`, `core/argf/readpartial_spec.rb`, `core/argf/rewind_spec.rb`, `core/argf/seek_spec.rb`, `core/argf/set_encoding_spec.rb`, `core/argf/skip_spec.rb`, `core/argf/to_io_spec.rb`, `core/argf/to_s_spec.rb`, `core/basicobject/basicobject_spec.rb`, `core/basicobject/instance_eval_spec.rb`, `core/binding/eval_spec.rb`, `core/binding/implicit_parameter_defined_spec.rb`, `core/binding/implicit_parameter_get_spec.rb`, `core/binding/implicit_parameters_spec.rb`, `core/dir/empty_spec.rb`, `core/dir/exist_spec.rb`, `core/exception/full_message_spec.rb`, `core/exception/name_spec.rb`, `core/exception/receiver_spec.rb`, `core/exception/syntax_error_spec.rb`, `core/exception/top_level_spec.rb`, `core/file/absolute_path_spec.rb`, `core/file/birthtime_spec.rb`, `core/file/ctime_spec.rb`, `core/file/initialize_spec.rb`, `core/file/realdirpath_spec.rb`, `core/file/realpath_spec.rb`, `core/hash/element_reference_spec.rb`, `core/io/buffer/free_spec.rb`, `core/io/buffer/resize_spec.rb`, `core/io/buffer/transfer_spec.rb`, `core/io/buffer/valid_spec.rb`, `core/io/buffer/view_spec.rb`, `core/io/copy_stream_spec.rb`, `core/io/eof_spec.rb`, `core/io/foreach_spec.rb`, `core/io/ioctl_spec.rb`, `core/io/nonblock_spec.rb`, `core/io/print_spec.rb`, `core/io/readbyte_spec.rb`, `core/io/readlines_spec.rb`, `core/io/reopen_spec.rb`, `core/io/tty_spec.rb`, `core/kernel/__dir___spec.rb`, `core/kernel/autoload_relative_spec.rb`, `core/kernel/autoload_spec.rb`, `core/kernel/chomp_spec.rb`, `core/kernel/chop_spec.rb`, `core/kernel/eval_spec.rb`, `core/kernel/require_relative_spec.rb`, `core/main/include_spec.rb`, `core/main/using_spec.rb`, `core/module/autoload_relative_spec.rb`, `core/module/autoload_spec.rb`, `core/module/const_added_spec.rb`, `core/module/module_eval_spec.rb`, `core/proc/source_location_spec.rb`, `core/proc/source_range_spec.rb`, `core/process/exec_spec.rb`, `core/process/setpriority_spec.rb`, `core/process/spawn_spec.rb`, `core/signal/trap_spec.rb`, `core/string/uplus_spec.rb`, `core/thread/backtrace/location/absolute_path_spec.rb`, `core/thread/backtrace/location/label_spec.rb`, `core/thread/backtrace/location/path_spec.rb`, `core/thread/backtrace/location/source_range_spec.rb`, `core/tracepoint/inspect_spec.rb`, `core/tracepoint/path_spec.rb`, `language/BEGIN_spec.rb`, `language/break_spec.rb`, `language/file_spec.rb`, `language/heredoc_spec.rb`, `language/it_parameter_spec.rb`, `language/magic_comment_spec.rb`, `language/module_spec.rb`, `language/predefined/data_spec.rb`, `language/predefined/toplevel_binding_spec.rb`, `language/source_encoding_spec.rb`

### integer literal too large to represent (55)

`core/array/pack/r_spec.rb`, `core/complex/coerce_spec.rb`, `core/float/ceil_spec.rb`, `core/float/divide_spec.rb`, `core/float/divmod_spec.rb`, `core/float/fdiv_spec.rb`, `core/float/floor_spec.rb`, `core/float/gte_spec.rb`, `core/float/rationalize_spec.rb`, `core/integer/abs_spec.rb`, `core/integer/bit_and_spec.rb`, `core/integer/bit_or_spec.rb`, `core/integer/bit_xor_spec.rb`, `core/integer/complement_spec.rb`, `core/integer/div_spec.rb`, `core/integer/divide_spec.rb`, `core/integer/divmod_spec.rb`, `core/integer/dup_spec.rb`, `core/integer/fdiv_spec.rb`, `core/integer/gcd_spec.rb`, `core/integer/left_shift_spec.rb`, `core/integer/lte_spec.rb`, `core/integer/minus_spec.rb`, `core/integer/modulo_spec.rb`, `core/integer/multiply_spec.rb`, `core/integer/numerator_spec.rb`, `core/integer/plus_spec.rb`, `core/integer/pow_spec.rb`, `core/integer/rationalize_spec.rb`, `core/integer/right_shift_spec.rb`, `core/integer/to_f_spec.rb`, `core/integer/uminus_spec.rb`, `core/io/ungetbyte_spec.rb`, `core/kernel/Float_spec.rb`, `core/kernel/srand_spec.rb`, `core/math/gamma_spec.rb`, `core/math/log2_spec.rb`, `core/numeric/numerator_spec.rb`, `core/numeric/to_c_spec.rb`, `core/numeric/uminus_spec.rb`, `core/range/max_spec.rb`, `core/range/to_a_spec.rb`, `core/rational/divmod_spec.rb`, `core/rational/exponent_spec.rb`, `core/rational/rationalize_spec.rb`, `core/rational/to_f_spec.rb`, `core/string/to_i_spec.rb`, `core/string/to_r_spec.rb`, `core/string/unpack/r_spec.rb`, `core/time/at_spec.rb`, `core/time/minus_spec.rb`, `core/time/plus_spec.rb`, `core/time/utc_spec.rb`, `language/case_spec.rb`, `language/numbers_spec.rb`

### unsupported Ruby syntax: PM_SPLAT_NODE (41)

`core/data/eql_spec.rb`, `core/data/equal_value_spec.rb`, `core/enumerable/chunk_while_spec.rb`, `core/enumerable/count_spec.rb`, `core/enumerable/cycle_spec.rb`, `core/enumerable/each_with_object_spec.rb`, `core/enumerable/filter_map_spec.rb`, `core/enumerable/find_index_spec.rb`, `core/enumerable/find_spec.rb`, `core/enumerable/grep_v_spec.rb`, `core/enumerable/include_spec.rb`, `core/enumerable/map_spec.rb`, `core/enumerable/max_by_spec.rb`, `core/enumerable/min_by_spec.rb`, `core/enumerable/minmax_by_spec.rb`, `core/enumerable/reject_spec.rb`, `core/enumerable/select_spec.rb`, `core/enumerable/slice_when_spec.rb`, `core/enumerator/lazy/to_enum_spec.rb`, `core/file/basename_spec.rb`, `core/file/printf_spec.rb`, `core/file/stat/birthtime_spec.rb`, `core/io/buffer/overlap_spec.rb`, `core/kernel/p_spec.rb`, `core/kernel/printf_spec.rb`, `core/kernel/private_methods_spec.rb`, `core/kernel/protected_methods_spec.rb`, `core/kernel/public_methods_spec.rb`, `core/kernel/singleton_methods_spec.rb`, `core/kernel/sprintf_spec.rb`, `core/module/private_instance_methods_spec.rb`, `core/module/protected_instance_methods_spec.rb`, `core/module/public_instance_methods_spec.rb`, `core/process/detach_spec.rb`, `core/process/kill_spec.rb`, `core/process/setrlimit_spec.rb`, `core/process/wait2_spec.rb`, `core/sizedqueue/new_spec.rb`, `core/time/strftime_spec.rb`, `language/array_spec.rb`, `language/send_spec.rb`

### unsupported Ruby syntax: PM_SINGLETON_CLASS_NODE (31)

`core/array/join_spec.rb`, `core/class/attached_object_spec.rb`, `core/class/inherited_spec.rb`, `core/class/superclass_spec.rb`, `core/enumerable/sum_spec.rb`, `core/enumerator/lazy/uniq_spec.rb`, `core/kernel/String_spec.rb`, `core/kernel/define_singleton_method_spec.rb`, `core/kernel/inspect_spec.rb`, `core/kernel/raise_spec.rb`, `core/kernel/singleton_class_spec.rb`, `core/marshal/dump_spec.rb`, `core/marshal/load_spec.rb`, `core/method/to_proc_spec.rb`, `core/module/define_method_spec.rb`, `core/module/private_class_method_spec.rb`, `core/module/private_spec.rb`, `core/module/protected_spec.rb`, `core/module/public_class_method_spec.rb`, `core/module/public_spec.rb`, `core/module/refine_spec.rb`, `core/numeric/coerce_spec.rb`, `core/thread/backtrace/location/base_label_spec.rb`, `core/unboundmethod/bind_call_spec.rb`, `core/unboundmethod/bind_spec.rb`, `core/unboundmethod/equal_value_spec.rb`, `language/alias_spec.rb`, `language/metaclass_spec.rb`, `language/singleton_class_spec.rb`, `language/string_spec.rb`, `language/variables_spec.rb`

### beginless and endless ranges are unsupported (30)

`core/comparable/clamp_spec.rb`, `core/enumerator/arithmetic_sequence/begin_spec.rb`, `core/enumerator/arithmetic_sequence/end_spec.rb`, `core/enumerator/product_spec.rb`, `core/kernel/caller_locations_spec.rb`, `core/matchdata/element_reference_spec.rb`, `core/matchdata/values_at_spec.rb`, `core/range/bsearch_spec.rb`, `core/range/clamp_spec.rb`, `core/range/clone_spec.rb`, `core/range/count_spec.rb`, `core/range/dup_spec.rb`, `core/range/each_spec.rb`, `core/range/equal_value_spec.rb`, `core/range/first_spec.rb`, `core/range/frozen_spec.rb`, `core/range/include_spec.rb`, `core/range/inspect_spec.rb`, `core/range/min_spec.rb`, `core/range/minmax_spec.rb`, `core/range/overlap_spec.rb`, `core/range/reverse_each_spec.rb`, `core/range/size_spec.rb`, `core/range/step_spec.rb`, `core/range/to_s_spec.rb`, `core/range/to_set_spec.rb`, `core/string/bit_count_spec.rb`, `core/struct/values_at_spec.rb`, `core/thread/backtrace_locations_spec.rb`, `language/range_spec.rb`

### unsupported Ruby syntax: PM_INTERPOLATED_REGULAR_EXPRESSION_NODE (16)

`core/array/initialize_spec.rb`, `core/encoding/inspect_spec.rb`, `core/fiber/set_scheduler_spec.rb`, `core/module/to_s_spec.rb`, `core/module/undef_method_spec.rb`, `core/proc/to_s_spec.rb`, `core/regexp/encoding_spec.rb`, `core/string/gsub_spec.rb`, `core/string/sub_spec.rb`, `core/thread/thread_variable_get_spec.rb`, `core/thread/thread_variable_set_spec.rb`, `core/thread/thread_variable_spec.rb`, `language/regexp/encoding_spec.rb`, `language/regexp/escapes_spec.rb`, `language/regexp/interpolation_spec.rb`, `language/regexp/modifiers_spec.rb`

### unsupported Ruby syntax: PM_SOURCE_LINE_NODE (16)

`core/kernel/caller_spec.rb`, `core/method/source_location_spec.rb`, `core/proc/syntax_tree_spec.rb`, `core/thread/backtrace/location/inspect_spec.rb`, `core/thread/backtrace/location/lineno_spec.rb`, `core/thread/backtrace/location/syntax_tree_spec.rb`, `core/thread/backtrace/location/to_s_spec.rb`, `core/thread/raise_spec.rb`, `core/thread/report_on_exception_spec.rb`, `core/thread/to_s_spec.rb`, `core/tracepoint/allow_reentry_spec.rb`, `core/tracepoint/enable_spec.rb`, `core/tracepoint/events/class_spec.rb`, `core/tracepoint/lineno_spec.rb`, `core/unboundmethod/source_location_spec.rb`, `language/ensure_spec.rb`

### unsupported Ruby syntax: PM_CONSTANT_PATH_WRITE_NODE (14)

`core/class/dup_spec.rb`, `core/class/new_spec.rb`, `core/exception/errno_spec.rb`, `core/exception/system_call_error_spec.rb`, `core/module/const_get_spec.rb`, `core/module/const_set_spec.rb`, `core/module/const_source_location_spec.rb`, `core/module/constants_spec.rb`, `core/module/deprecate_constant_spec.rb`, `core/module/name_spec.rb`, `core/module/prepend_spec.rb`, `core/module/remove_const_spec.rb`, `core/module/set_temporary_name_spec.rb`, `language/constants_spec.rb`

### unsupported Ruby syntax: PM_DEFINED_NODE (13)

`core/basicobject/instance_exec_spec.rb`, `core/file/constants_spec.rb`, `core/file/to_path_spec.rb`, `core/io/flush_spec.rb`, `core/module/ancestors_spec.rb`, `core/process/clock_gettime_spec.rb`, `core/set/flatten_spec.rb`, `core/set/proper_subset_spec.rb`, `core/set/subset_spec.rb`, `core/string/freeze_spec.rb`, `language/class_spec.rb`, `language/defined_spec.rb`, `language/pattern_matching_spec.rb`

### unsupported Ruby syntax: PM_X_STRING_NODE (7)

`core/dir/pwd_spec.rb`, `core/file/expand_path_spec.rb`, `core/process/daemon_spec.rb`, `core/process/gid_spec.rb`, `core/process/groups_spec.rb`, `core/process/initgroups_spec.rb`, `core/process/uid_spec.rb`

### unsupported Ruby syntax: PM_ALIAS_METHOD_NODE (6)

`core/kernel/public_send_spec.rb`, `core/kernel/send_spec.rb`, `core/method/original_name_spec.rb`, `core/module/method_added_spec.rb`, `core/module/module_function_spec.rb`, `core/unboundmethod/original_name_spec.rb`

### unsupported Ruby syntax: PM_INTERPOLATED_X_STRING_NODE (6)

`core/dir/home_spec.rb`, `core/file/atime_spec.rb`, `core/file/mtime_spec.rb`, `core/kernel/backtick_spec.rb`, `core/kernel/system_spec.rb`, `language/execution_spec.rb`

### unsupported Ruby syntax: PM_RESCUE_MODIFIER_NODE (6)

`core/dir/pos_spec.rb`, `core/dir/to_path_spec.rb`, `core/enumerator/next_spec.rb`, `core/io/seek_spec.rb`, `core/mutex/lock_spec.rb`, `language/optional_assignments_spec.rb`

### unsupported Ruby syntax: PM_BACK_REFERENCE_READ_NODE (5)

`core/enumerator/lazy/grep_spec.rb`, `core/enumerator/lazy/grep_v_spec.rb`, `core/kernel/to_enum_spec.rb`, `core/matchdata/post_match_spec.rb`, `core/matchdata/pre_match_spec.rb`

### unsupported Ruby syntax: PM_NUMBERED_REFERENCE_READ_NODE (5)

`core/enumerable/grep_spec.rb`, `core/kernel/gsub_spec.rb`, `core/string/partition_spec.rb`, `core/symbol/match_spec.rb`, `language/regexp/back-references_spec.rb`

### unsupported Ruby syntax: PM_IMAGINARY_NODE (4)

`core/complex/finite_spec.rb`, `core/complex/infinite_spec.rb`, `core/complex/polar_spec.rb`, `core/complex/rectangular_spec.rb`

### unsupported Ruby syntax: PM_INTERPOLATED_SYMBOL_NODE (4)

`core/fiber/storage_spec.rb`, `core/hash/transform_keys_spec.rb`, `core/symbol/name_spec.rb`, `language/symbol_spec.rb`

### unsupported Ruby syntax: PM_RATIONAL_NODE (4)

`core/complex/to_r_spec.rb`, `core/integer/ceildiv_spec.rb`, `core/kernel/Rational_spec.rb`, `core/time/inspect_spec.rb`

### unsupported Ruby syntax: PM_IMPLICIT_NODE (3)

`core/exception/cause_spec.rb`, `core/hash/hash_spec.rb`, `core/kernel/method_spec.rb`

### unsupported Ruby syntax: PM_FLIP_FLOP_NODE (2)

`language/if_spec.rb`, `language/precedence_spec.rb`

### unsupported Ruby syntax: PM_SOURCE_ENCODING_NODE (2)

`core/string/encoding_spec.rb`, `language/encoding_spec.rb`

### unsupported Ruby syntax: PM_UNDEF_NODE (2)

`core/method/super_method_spec.rb`, `language/undef_spec.rb`

### unsupported Ruby syntax: PM_BLOCK_ARGUMENT_NODE (1)

`language/super_spec.rb`

### unsupported Ruby syntax: PM_CALL_OPERATOR_WRITE_NODE with `&.` (1)

`language/safe_navigator_spec.rb`

### unsupported Ruby syntax: `for` variable other than local variables (1)

`language/for_spec.rb`

### unsupported rescue binding (1)

`language/rescue_spec.rb`
