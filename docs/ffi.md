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
| `:pointer` | `void *` | FFI::Pointer, FFI::Struct, FFI::MemoryPointer, FFI::Function, or nil |
| `:int_array` | `int *` | Array of C-range integers, or nil (arguments only) |
| `:string_array` | `char **` | Array of strings/nil, or nil (arguments only) |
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

## Shared memory

```ruby
buffer = FFI::MemoryPointer.new(:int, 3)
buffer.write_array_of_int([1, 2, 3])
# Pass buffer or buffer.to_ptr to a C function accepting :pointer.
puts buffer.read_array_of_int(3)
puts buffer.read_int
buffer.write_int(42)

text = FFI::MemoryPointer.new(:char, 64)
text.write_string('hello')
puts text.read_string
```

`MemoryPointer.new(type, count = 1)` allocates zero-initialized, aligned storage.
Allocation types are `:int`, `:pointer`, `:string` (pointer-sized slots), and
`:char`/`:uchar` (bytes). `size` reports bytes. Counts must be nonnegative and
all reads/writes are bounded by the allocation. `read_int`/`write_int` and
`read_array_of_int`/`write_array_of_int` start at offset zero. `write_string`
copies bytes and a terminating NUL; `read_string` reads to the first NUL or
buffer end. `read_string(length)` copies exactly that many bytes, including
embedded NULs. Buffers are released with their owning environment; `to_ptr`
retains the source object. Keep the owner alive while C retains the address.

For `:int_array` arguments, Fola creates contiguous C ints and copies C's
mutations back into the array after a successful call. Pass the array length
separately if the C API requires one. `:string_array` creates a NULL-terminated
vector of copied C strings; nil elements become NULL. String arrays are input
only. Both array conversions last for the duration of the call. Use a
`MemoryPointer` when C retains or shares mutable memory across calls. Array
types cannot be used as return types, struct field types, or callback types,
since those positions provide no length information.

## Callbacks

```ruby
# C signature: int apply(int (*callback)(int), int value)
module Native
  extend FFI::Library
  ffi_lib './libexample.so'
  attach_function :apply, [:pointer, :int], :int
end

increment = FFI::Function.new(:int, [:int]) { |value| value + 1 }
puts Native.apply(increment, 41) # 42
```

`FFI::Function.new(return_type, argument_types) { ... }` creates an executable
C function pointer using libffi. Pass it directly to a `:pointer` parameter,
store it in a pointer struct field, or use `to_ptr`. Callbacks support `:int`,
`:string`, and `:pointer` arguments/results, plus `:void` results. They capture
local variables and can call native functions again. Returned callback strings
are copied into storage owned by the callback and remain valid for its lifetime.
Borrowed pointer results require their owners to remain alive.

C may retain the callback between FFI calls while its Fola owner is alive.
Callbacks must run synchronously on the thread executing a Fola FFI call;
callbacks from foreign threads or outside an active FFI call do not execute
Fola code and return zero/NULL. Callback exceptions or invalid results produce
zero/NULL at the C boundary and propagate to Fola after the enclosing native
call returns. C must tolerate this error value. Closures and executable memory
are released with the owning environment.

This foundation supports fixed signatures and structs passed by pointer.
Variadic functions, other numeric widths, struct values passed or returned by
value, and nested structs require additional support. Declare the exact C signature: `:int` must not be used for
`size_t`, `long`, or other differently sized types.
