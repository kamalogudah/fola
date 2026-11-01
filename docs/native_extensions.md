# Zig native extensions (ABI v1)

Build Fola with Zig 0.16, then compile the example:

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
require './native_math.so' # true
require './native_math.so' # false
puts NativeMath.add(19, 23) # 42
```

`require 'native_math'` also searches `$LOAD_PATH` (`fola run -I DIR script.fola`
or `FOLALIB`) with `.fola`, `.rb`, then the platform shared-library suffix.
Resolved paths are canonicalized, so aliases and symlinks load once.
A failed load raises `LoadError` and is removed from `$LOADED_FEATURES` for retry.
Native loading does not require installing a source parser in embedded runtimes.

## Registration and lifetime

Import `fola_ext` in Zig and export:

```zig
export fn fola_ext_init(version: u32) callconv(.c) ?*const ext.Extension
```

The host passes `ext.abi_version`. Return null if initialization fails or the
version is unsupported. Otherwise return a pointer to a static `ext.Extension`
with the matching version, a top-level module name beginning with an uppercase
ASCII letter, and a method table. Names and descriptors must remain valid until
unload. Duplicate method names, null callbacks, invalid descriptors, incompatible
versions, and module-name collisions are rejected. A module cannot replace an
existing constant. The library stays open until the root environment is destroyed;
there is no public unload operation while method pointers can still be called.
The init function should avoid external side effects because the host may reject
its descriptor after initialization.

Each method has a fixed arity and a C calling convention callback accepting an
array of signed 64-bit integers, its length, and an output integer pointer. Return
zero after setting the output; nonzero raises `RuntimeError`. Fola checks arity
and argument types before entering native code. ABI v1 intentionally covers
Integer calls; strings, collections, objects, and the broader standard-type API
are the separate #150 work. No Zig slices, Fola internals, or allocators cross
the ABI. Native extensions execute with the process's privileges.

The equivalent C declarations are in `include/fola_ext.h`, installed under
`zig-out/include`. The Zig SDK and C header must be updated together for a new
ABI version. See `examples/native_math.zig` for a complete extension with checked
integer overflow.

Run `zig build test-extension` for loader, registration, and compilation tests.
