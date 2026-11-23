# ruby/spec status

How much of [ruby/spec](https://github.com/ruby/spec) fola runs through its MSpec shim.

> **Snapshot.** Core/language and library rerun on 2026-11-23 with real version/platform guards (issue #245; fola reports Ruby 3.4.0, x86_64-linux), each with 2 jobs. The "Syntax load errors" section below is from the 2026-11-17 run.

## Summary

### core/ and language/

Files: 2237  pass=113  partial=1584  loaderror=513  timeout=11  crash=16
Examples (files that loaded): 12576  passed=2325 (18.5%)  failed=1017  errored=9234
Files that load: 1697/2237 (75.9%)  fully passing: 113

### Why files don't load

-   121  SyntaxError: singleton method receiver must be self
-   102  SyntaxError: unsupported Ruby syntax: PM_SOURCE_FILE_NODE
-    53  runner UnsupportedNode
-    35  SyntaxError: unsupported Ruby syntax: PM_SINGLETON_CLASS_NODE
-    32  SyntaxError: integer literal too large to represent
-    31  SyntaxError: beginless and endless ranges are unsupported
-    17  SyntaxError: unsupported Ruby syntax: PM_INTERPOLATED_REGULAR_EXPRESSION_NODE
-    16  NoMethodError: undefined method '_' for main
-    16  SyntaxError: unsupported Ruby syntax: PM_SOURCE_LINE_NODE
-    14  SyntaxError: unsupported Ruby syntax: PM_CONSTANT_PATH_WRITE_NODE
-     7  SyntaxError: unsupported Ruby syntax: PM_X_STRING_NODE
-     6  SyntaxError: unsupported Ruby syntax: PM_RATIONAL_NODE
-     6  SyntaxError: unsupported Ruby syntax: PM_INTERPOLATED_X_STRING_NODE
-     6  SyntaxError: unsupported Ruby syntax: PM_RESCUE_MODIFIER_NODE
-     6  no output
-     6  SyntaxError: unsupported Ruby syntax: PM_ALIAS_METHOD_NODE
-     5  SyntaxError: unsupported Ruby syntax: PM_NUMBERED_REFERENCE_READ_NODE
-     5  SyntaxError: unsupported Ruby syntax: PM_BACK_REFERENCE_READ_NODE
-     4  SyntaxError: unsupported Ruby syntax: PM_IMAGINARY_NODE
-     4  SyntaxError: unsupported Ruby syntax: PM_IMPLICIT_NODE
-     4  runner Thrown
-     4  SyntaxError: unsupported Ruby syntax: PM_INTERPOLATED_SYMBOL_NODE
-     3  Segmentation fault in walk (vm/regexp.zig)
-     2  runner OutOfMemory
-     2  runner Break

### Why examples fail

-  2903  NameError: uninitialized constant _
-   932  NoMethodError: undefined method '_' for an instance of String
-   652  TypeError: type mismatch
-   520  NoMethodError: undefined method '_' for nil
-   387  mspec helper missing: instance_variable_get
-   337  ArgumentError: wrong number of arguments
-   179  mspec helper missing: new_fd
-   144  mspec helper missing: new_io
-   143  ZeroDivisionError: divided by 0
-   142  NoMethodError: undefined method '_' for class IO
-   135  NoMethodError: undefined method '_' for an instance of Object
-   122  NoMethodError: undefined method '_' for an instance of Integer
-   107  NoMethodError: undefined method '_' for class File
-   103  LocalJumpError: no block given (yield)
-   102  NoMethodError: undefined method '_' for an instance of Symbol
-    96  NoMethodError: undefined method '_' for module ArraySpecs
-    93  NoMethodError: undefined method '_' for an instance of Hash
-    91  mspec helper missing: Float
-    90  NoMethodError: undefined method '_' for an instance of Array
-    90  Expected ArgumentError but got NoMethodError: undefined method '_' for an instance of String
-    81  NoMethodError: undefined method '_' for an instance of MSpecMockObject
-    80  NoMethodError: undefined method '_' for module Kernel
-    78  NoMethodError: undefined method '_' for an instance of Proc
-    73  NoMethodError: undefined method '_' for an instance of MatchData
-    69  NoMethodError: undefined method '_' for module Process

### By area (files / loaded / fully passing / examples passed of run)

| area | files | loaded | passing files | examples |
|---|---:|---:|---:|---:|
| core/argf | 35 | 7 | 0 | 0/8 |
| core/array | 132 | 84 | 7 | 236/1040 |
| core/basicobject | 14 | 8 | 0 | 9/56 |
| core/binding | 12 | 8 | 1 | 27/48 |
| core/builtin_constants | 1 | 1 | 0 | 0/17 |
| core/class | 8 | 2 | 0 | 2/9 |
| core/comparable | 7 | 6 | 0 | 1/28 |
| core/complex | 43 | 38 | 0 | 7/134 |
| core/conditionvariable | 4 | 2 | 1 | 1/2 |
| core/data | 13 | 12 | 0 | 0/75 |
| core/dir | 34 | 24 | 1 | 140/317 |
| core/encoding | 45 | 44 | 0 | 0/652 |
| core/enumerable | 61 | 31 | 0 | 7/225 |
| core/enumerator | 73 | 57 | 0 | 7/267 |
| core/env | 45 | 36 | 2 | 48/168 |
| core/exception | 39 | 19 | 2 | 18/98 |
| core/false | 9 | 8 | 3 | 6/12 |
| core/fiber | 15 | 11 | 1 | 11/92 |
| core/file | 111 | 99 | 4 | 135/604 |
| core/filetest | 25 | 25 | 1 | 34/87 |
| core/float | 50 | 45 | 3 | 59/218 |
| core/gc | 18 | 18 | 0 | 0/50 |
| core/hash | 69 | 51 | 4 | 57/279 |
| core/integer | 70 | 50 | 6 | 90/330 |
| core/io | 109 | 88 | 4 | 11/1394 |
| core/kernel | 118 | 81 | 10 | 280/1000 |
| core/main | 7 | 5 | 0 | 2/28 |
| core/marshal | 6 | 4 | 0 | 6/21 |
| core/matchdata | 30 | 24 | 1 | 31/125 |
| core/math | 29 | 28 | 2 | 77/213 |
| core/method | 27 | 18 | 2 | 0/43 |
| core/module | 86 | 54 | 1 | 45/354 |
| core/mutex | 7 | 5 | 4 | 14/28 |
| core/nil | 18 | 17 | 8 | 13/26 |
| core/numeric | 46 | 42 | 1 | 12/106 |
| core/objectspace | 29 | 28 | 0 | 0/100 |
| core/proc | 26 | 16 | 0 | 15/112 |
| core/process | 92 | 82 | 1 | 6/193 |
| core/queue | 15 | 15 | 0 | 2/49 |
| core/random | 10 | 10 | 0 | 27/87 |
| core/range | 35 | 14 | 0 | 9/51 |
| core/rational | 32 | 29 | 1 | 4/121 |
| core/refinement | 8 | 7 | 3 | 6/10 |
| core/regexp | 24 | 23 | 2 | 30/175 |
| core/ruby | 1 | 1 | 1 | 0/0 |
| core/set | 57 | 55 | 0 | 0/166 |
| core/signal | 3 | 2 | 1 | 8/10 |
| core/sizedqueue | 16 | 16 | 0 | 5/66 |
| core/string | 151 | 126 | 12 | 310/1937 |
| core/struct | 30 | 25 | 0 | 0/99 |
| core/symbol | 29 | 27 | 4 | 18/151 |
| core/systemexit | 2 | 2 | 0 | 0/6 |
| core/thread | 55 | 39 | 3 | 50/197 |
| core/threadgroup | 5 | 2 | 0 | 0/4 |
| core/time | 66 | 59 | 5 | 149/317 |
| core/tracepoint | 20 | 14 | 0 | 0/29 |
| core/true | 9 | 8 | 3 | 6/12 |
| core/unboundmethod | 21 | 16 | 2 | 0/40 |
| core/warning | 5 | 5 | 0 | 0/31 |
| language | 67 | 20 | 6 | 156/306 |
| language/predefined | 2 | 0 | 0 | 0/0 |
| language/regexp | 11 | 4 | 0 | 138/153 |


### library/

Files: 1527  pass=128  partial=718  loaderror=676  timeout=5  crash=0
Examples (files that loaded): 2974  passed=415 (14.0%)  failed=100  errored=2459
Files that load: 846/1527 (55.4%)  fully passing: 128

### Why files don't load

-    93  LoadError: cannot load such file -- matrix
-    86  LoadError: cannot load such file -- cgi
-    59  LoadError: cannot load such file -- stringio
-    48  LoadError: cannot load such file -- bigdecimal
-    44  LoadError: cannot load such file -- strscan
-    42  LoadError: cannot load such file -- csv
-    33  SyntaxError: unsupported Ruby syntax: PM_RESCUE_MODIFIER_NODE
-    25  SyntaxError: unsupported Ruby syntax: PM_SOURCE_FILE_NODE
-    24  LoadError: cannot load such file -- zlib
-    20  LoadError: cannot load such file -- syslog
-    15  LoadError: cannot load such file -- openssl
-    13  LoadError: cannot load such file -- etc
-    13  LoadError: cannot load such file -- ostruct
-    11  LoadError: cannot load such file -- erb
-    11  LoadError: cannot load such file -- open3
-    11  LoadError: cannot load such file -- prime
-    10  LoadError: cannot load such file -- digest
-    10  LoadError: cannot load such file -- getoptlong
-     8  LoadError: cannot load such file -- coverage
-     8  NoMethodError: undefined method '_' for main
-     7  SyntaxError: unsupported Ruby syntax: PM_SINGLETON_CLASS_NODE
-     6  LoadError: cannot load such file -- base64
-     6  SyntaxError: integer literal too large to represent
-     6  SyntaxError: unsupported Ruby syntax: PM_X_STRING_NODE
-     6  LoadError: cannot load such file -- ipaddr

### Why examples fail

-  1127  NameError: uninitialized constant _
-   407  NoMethodError: undefined method '_' for nil
-   183  LocalJumpError: no block given (yield)
-   122  NoMethodError: undefined method '_' for class Socket
-    98  TypeError: type mismatch
-    51  NoMethodError: undefined method '_' for an instance of Example
-    47  NoMethodError: undefined method '_' for class BasicSocket
-    40  NoMethodError: undefined method '_' for class Net::HTTP
-    27  mspec helper missing: new_datetime
-    26  Expected SocketError but got NameError: uninitialized constant _
-    26  mspec helper missing: suppress_warning
-    22  NoMethodError: undefined method '_' for an instance of MSpecOperator
-    20  NoMethodError: undefined method '_' for class Date
-    20  NoMethodError: undefined method '_' for an instance of Pathname
-    19  ArgumentError: wrong number of arguments
-    17  NoMethodError: undefined method '_' for an instance of TCPServer
-    15  NoMethodError: undefined method '_' for an instance of Date
-    15  NoMethodError: undefined method '_' for an instance of MSpecMockObject
-    14  NoMethodError: undefined method '_' for an instance of Integer
-    14  NoMethodError: undefined method '_' for an instance of Socket
-    13  NoMethodError: undefined method '_' for an instance of Net::HTTP
-    12  NoMethodError: undefined method '_' for class Fiber
-    11  Date::Error: invalid date
-    10  NoMethodError: undefined method '_' for an instance of URI::HTTP
-     9  NoMethodError: undefined method '_' for module URI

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
| library/date | 111 | 111 | 32 | 214/351 |
| library/datetime | 36 | 36 | 3 | 86/164 |
| library/delegate | 24 | 21 | 0 | 8/66 |
| library/digest | 68 | 56 | 0 | 0/97 |
| library/drb | 1 | 0 | 0 | 0/0 |
| library/erb | 13 | 0 | 0 | 0/0 |
| library/etc | 19 | 0 | 0 | 0/0 |
| library/expect | 1 | 0 | 0 | 0/0 |
| library/fiddle | 1 | 0 | 0 | 0/0 |
| library/find | 2 | 0 | 0 | 0/0 |
| library/getoptlong | 10 | 0 | 0 | 0/0 |
| library/io-wait | 3 | 1 | 0 | 0/10 |
| library/ipaddr | 6 | 0 | 0 | 0/0 |
| library/irb | 1 | 0 | 0 | 0/0 |
| library/logger | 14 | 13 | 0 | 0/88 |
| library/matrix | 97 | 3 | 0 | 0/10 |
| library/mkmf | 1 | 1 | 0 | 0/1 |
| library/monitor | 6 | 0 | 0 | 0/0 |
| library/net-ftp | 56 | 21 | 1 | 0/74 |
| library/net-http | 131 | 121 | 3 | 14/380 |
| library/objectspace | 7 | 0 | 0 | 0/0 |
| library/observer | 5 | 5 | 0 | 0/8 |
| library/open3 | 11 | 0 | 0 | 0/0 |
| library/openssl | 19 | 4 | 1 | 0/3 |
| library/openstruct | 13 | 0 | 0 | 0/0 |
| library/optionparser | 2 | 0 | 0 | 0/0 |
| library/pathname | 21 | 19 | 6 | 24/73 |
| library/pp | 1 | 0 | 0 | 0/0 |
| library/prime | 11 | 0 | 0 | 0/0 |
| library/random | 1 | 0 | 0 | 0/0 |
| library/rbconfig | 5 | 0 | 0 | 0/0 |
| library/readline | 25 | 25 | 0 | 0/53 |
| library/resolv | 4 | 0 | 0 | 0/0 |
| library/ripper | 2 | 0 | 0 | 0/0 |
| library/rubygems | 2 | 0 | 0 | 0/0 |
| library/securerandom | 5 | 4 | 0 | 0/16 |
| library/shellwords | 1 | 0 | 0 | 0/0 |
| library/singleton | 7 | 7 | 0 | 0/14 |
| library/socket | 188 | 168 | 2 | 13/1040 |
| library/stringio | 64 | 30 | 0 | 0/261 |
| library/stringscanner | 44 | 0 | 0 | 0/0 |
| library/syslog | 20 | 0 | 0 | 0/0 |
| library/tempfile | 10 | 10 | 3 | 23/49 |
| library/thread | 2 | 2 | 0 | 0/2 |
| library/time | 6 | 6 | 0 | 0/7 |
| library/timeout | 2 | 0 | 0 | 0/0 |
| library/tmpdir | 2 | 1 | 1 | 1/1 |
| library/uri | 105 | 104 | 3 | 32/200 |
| library/weakref | 5 | 2 | 0 | 0/4 |
| library/win32ole | 74 | 73 | 73 | 0/0 |
| library/yaml | 9 | 1 | 0 | 0/1 |
| library/zlib | 42 | 0 | 0 | 0/0 |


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
