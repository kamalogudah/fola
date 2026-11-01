# C FFI

Fola's builtin `ffi` library loads shared libraries and binds fixed C function
signatures. Install libffi's development package before building Fola (see
[Getting Started](getting-started.md)). Run `zig build test-ffi` for focused tests.

```ruby
require 'ffi'

module LibC
  extend FFI::Library
  ffi_lib FFI::LIBC
  attach_function :getpid, [], :int
  attach_function :absolute, :abs, [:int], :int
end

puts LibC.getpid       # Same result as Process.pid
puts LibC.absolute(-7) # 7
```

`ffi_lib 'c'` and `ffi_lib FFI::LIBC` select the platform C library on Linux
and macOS. Other strings are passed to the system shared-library loader; use
an installed library name or an explicit path. Multiple arguments load multiple
libraries. An array tries alternative names until one loads, for example
`ffi_lib ['libexample.so.1', 'libexample.so']`. Symbols are searched in library
load order. Each module owns its handles and releases them when its environment
is destroyed. Adding libraries preserves existing bindings.

`attach_function :name, [:argument_type, ...], :return_type` binds a symbol to
a module method. `attach_function :method_name, :c_symbol, [...], :return_type`
binds under an alias. Reattaching replaces that method's signature.

| Type | C type | Fola argument/result |
| --- | --- | --- |
| `:int` | signed C `int` | Integer in the C int range |
| `:string` | NUL-terminated `char *` | String or nil for NULL |
| `:pointer` | `void *` | FFI::Pointer, FFI::Struct instance, or nil |
| `:void` | `void` | Return type only; produces nil |

String arguments are copied into temporary NUL-terminated storage for the call;
embedded NULs are rejected. Returned strings are copied into Fola storage. A C
function must not retain an argument string after the call. Pointers returned
by C are borrowed: release owned allocations with the library's corresponding
free function. Pointer objects expose `address`/`to_i`. NULL pointer returns
become nil. Function argument counts and values are validated before calling C.

Missing libraries raise `LoadError`; missing symbols raise
`FFI::NotFoundError`, a subclass of `LoadError`. Invalid signatures raise
`ArgumentError`, and incompatible values raise `TypeError`.

## Struct buffers

```ruby
class Record < FFI::Struct
  layout :number, :int, :text, :string, :data, :pointer
end

record = Record.new
record[:number] = -3
record[:text] = 'hello'
puts record[:number]
puts Record.size
puts Record.offset_of(:text)
# Pass record directly to a :pointer parameter, or use record.to_ptr.
```

Layouts use native C field alignment and trailing padding. Define a layout once
before allocating instances. New buffers are zero-initialized. Field reads and
writes use `[]` and `[]=`; string field assignments own a stable copy for the
instance's lifetime. A struct's `to_ptr` keeps the source instance reachable.
Keep borrowed pointer owners alive for as long as C uses their memory. C may
modify the buffer during a call; subsequent field reads see those changes.

This foundation supports fixed signatures with the four types above, and
structs passed by pointer. Variadic functions, other numeric widths, struct
values passed or returned by value, nested structs, and callbacks require
additional support. Declare the exact C signature: `:int` must not be used for
`size_t`, `long`, or other differently sized types.
