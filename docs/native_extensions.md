# Zig native extensions (ABI v2)

Build Fola with Zig 0.16, then compile the fast-math example:

```sh
zig build
zig-out/bin/fola extension build examples/native_math.zig -o ./native_math.so
```

Use `.dylib` on macOS or `.dll` on Windows. The compiler produces a shared
library for the host platform, links libc, and uses ReleaseSafe optimization.
Zig must be on PATH; `--zig /path/to/zig` selects another executable. The SDK
is installed alongside Fola as `fola_ext.zig`; `--sdk PATH` overrides it.
Arguments are passed directly to Zig without shell interpolation, and compiler
diagnostics and failures are propagated.

```ruby
require './native_math.so' # true; subsequent requires return false
puts NativeMath.add(19, 23) # 42 (checked signed 64-bit addition)
puts NativeMath.sqrt(9) # 3.0
puts NativeMath.dot([1, 2.5], [3, 4]) # 13.0
```

`require 'native_math'` also searches `$LOAD_PATH` (`fola run -I DIR script.fola`
or `FOLALIB`) with `.fola`, `.rb`, then the platform shared-library suffix.
Resolved paths are canonicalized, so aliases and symlinks load once.
A failed load raises `LoadError` and is removed from `$LOADED_FEATURES` for retry.
Native loading does not require installing a source parser in embedded runtimes.

## Registration

Import `fola_ext` in Zig and export:

```zig
export fn fola_ext_init(version: u32) callconv(.c) ?*const ext.Extension
```

The host passes `ext.abi_version` (2). Return null if initialization fails or the
version is unsupported. Return a static `ext.Extension` containing a module name,
module method table, and optional `classes` / `class_count`. Each `ext.Class`
defines a top-level class constant and its method table. Names must begin with an
uppercase ASCII letter and contain only ASCII letters, digits, or underscores.
Class descriptors define ordinary Fola classes: `.new` allocates an instance and
invokes the native `initialize` method if present. Its return value is ignored.

Each `ext.Method` has a name, fixed arity, callback, and `instance` flag:
0 defines a module or singleton method, 1 defines a class instance method.
Instance methods are also available to subclasses. Module tables only accept 0.
Duplicate names within the same method kind, null callbacks, arities above 1024,
invalid descriptors, incompatible versions, and constant collisions are rejected.
Registration of the module and all classes is atomic. Names and descriptors must
remain valid until unload. The library stays open until the root environment is
destroyed; there is no public unload while callbacks can still be called.
Init should avoid external side effects because its descriptor can be rejected.

ABI v2 changes callback and descriptor layouts. ABI v1 libraries must be rebuilt;
they are rejected before the host reads the v2 descriptor fields. Keep the Zig
SDK and `include/fola_ext.h` in sync. The header is installed under
`zig-out/include`; no Zig slices, runtime layouts, or allocators cross the ABI.

## Values and memory

Callbacks use the C calling convention:

```zig
fn echo(ctx: *const ext.Context, self: ext.Value,
    args: [*]const ext.Value, count: usize, result: *ext.Value) callconv(.c) c_int
```

The host checks arity before calling. `self` is the module/class for singleton
methods and the instance for instance methods. Set `result` and return zero;
nonzero raises `RuntimeError` unless the callback raised a specific exception.
The default result is nil. `ext.Value` is an extern struct with a fixed u32 tag
and an extern payload union. Only read the union member selected by the tag:

| Tag | Payload | Meaning |
| --- | --- | --- |
| nil | ignored | nil |
| boolean | boolean: u8 | Exactly 0 or 1 |
| integer | integer: i64 | Signed 64-bit Integer |
| float | float: f64 (`floating` in C) | Float, including NaN/infinity |
| string / symbol | bytes: { data, len } | Binary-safe byte sequence |
| big_integer | bytes | Signed decimal Integer beyond i64 |
| array | array: { data, len } | Contiguous array of Values |
| hash | hash: { data, len } | Ordered array of { key, value } pairs |
| object / class | handle: usize | Opaque reference issued during this call |

Strings and collections are copied in both directions. Mutating a native buffer
does not mutate a Fola argument. Nested arrays and hashes preserve scalar key
types and insertion order. Shared collection references are copied independently;
collection identity and cycles are not preserved. Objects/classes round-trip by
identity. Handles are valid only for the current call and must never be forged,
retained, dereferenced, or reused by another call. Proc, Method, and Binding
values are unsupported and raise `TypeError`.

Arguments, handles, and `Context` are borrowed until the callback returns.
Never free host memory or retain these pointers. For generated result storage,
call `ctx.alloc(ctx.data, byte_count)` (16-byte aligned, null on allocation
failure); the host releases it after importing the result. Static storage is also
valid. Stack buffers must not be returned because result import occurs after the
callback returns. All returned pointer/length pairs must reference readable
memory until import finishes. A null pointer is permitted only with length zero.
The host validates tags, boolean values, decimal digits, handles, and collection
shape, with a nesting limit of 64 and limits of 1,000,000 bytes/items per span and 1,000,000 value nodes per call in each direction. Invalid or
unsupported values raise `TypeError`. Native code is trusted and executes with
the process's privileges; pointer validation cannot isolate unsafe native code.

## Instance state and exceptions

`ctx.get_ivar(ctx.data, self, name, &result)` and
`ctx.set_ivar(ctx.data, self, name, value)` read and write object state. Names are
byte spans beginning with `@` (not `@@`); absent fields return nil. Set copies
the value into Fola storage, so it survives subsequent calls. Both return zero
on success; errors are recorded by the host and propagated after the callback.

`ctx.raise(ctx.data, class_name, message)` raises a named Fola exception. Both
arguments are byte spans and are copied immediately, so stack buffers are safe
here. The first raise wins. The exception is propagated even if the callback
returns zero. Builtin exception classes and existing user exception subclasses
are supported; unknown names and classes outside the Exception hierarchy raise
`TypeError`. The message and normal Fola backtrace are available to rescue.
No longjmp or Zig error union crosses the boundary: finish the callback normally.
For example, `NativeMath.sqrt(-1)` raises `ArgumentError` with a domain message.

Run `zig build test-extension` for marshalling, loader, class registration,
exception propagation, C compatibility, and compilation tests.
