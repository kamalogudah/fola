# Sandbox mode and taint checking

Fola checks selected runtime operations against a security policy.
Review the [limits of these checks](#how-it-is-enforced) before use. The policy can deny
filesystem changes, processes, the network, and native code. It can also
confine file access to one directory, allow only listed hosts, and stop
data that came from outside the program (*tainted* data) from naming files,
hosts, commands, or code to load.

There are three ways to set a policy:

- `fola run` options set it for the whole program.
- `Fola::Sandbox.run { ... }` sets it for one block.
- `$SAFE = n` raises the safe level from that point on.

A refused operation raises `SecurityError`. `SecurityError` is not a
`StandardError`, so a bare `rescue` doesn't catch it:

```ruby
require 'fola/sandbox'

Fola::Sandbox.run do
  File.delete("data.db")
rescue SecurityError => e
  puts e.message   # filesystem change denied by sandbox - File.delete
end
```

## Sandbox mode

Sandbox mode denies the following:

| Operation | Examples | Unless |
|-----------|----------|--------|
| Changing files and directories | `File.write`, `File.delete`, `File.open(path, "w")`, `Dir.mkdir`, `FileUtils.rm_rf`, `chmod` | `writable: true` / `--sandbox-writable` |
| Starting or signalling processes | `Process.spawn`, `exec`, `fork`, `Process.kill` | never |
| Network access | `TCPSocket.new`, `TCPServer.new`, `UDPSocket`, `Net::HTTP`, Redis | the host is on the allow list |
| Native code | `ffi_lib`, native extensions | never |
| SQLite files | `SQLite3::Database.new("app.db")` | never; `":memory:"` is allowed |
| Ending the process | `exit`, `abort`, `Process.exit` | only refused inside `Fola::Sandbox.run` |

Reading files is still allowed. To restrict reads as well, set a root
directory.

### Run a whole program sandboxed

```sh
fola run --sandbox untrusted.fola
fola run --sandbox-root=./data --sandbox-writable untrusted.fola
fola run --sandbox --allow-net=api.example.com:443,localhost untrusted.fola
fola run --safe=1 cgi.fola
```

| Option | Meaning |
|--------|---------|
| `--sandbox` | Turn on sandbox mode. |
| `--sandbox-root=DIR` | Confine all file access to `DIR`. Implies `--sandbox`. |
| `--sandbox-writable` | Allow file changes, inside the root if one is set. Implies `--sandbox`. |
| `--allow-net=HOSTS` | A comma-separated network allow list. Without `--sandbox`, it only restricts the network. |
| `--safe=N` | Start with `$SAFE = N`, where `N` is 0 to 4. |

An invalid value, such as `--safe=7` or `--allow-net=host:http`, is a usage
error. The program exits before it starts.

### Sandbox one block

`Fola::Sandbox.run(**options) { ... }` runs the block in sandbox mode and
returns the block's value. When the block returns or raises, the previous
policy is restored.

```ruby
require 'fola/sandbox'

result = Fola::Sandbox.run(root: "jail", writable: true, network: ["localhost:6379"], safe: 1) do
  File.write("jail/out.txt", "ok")   # allowed: inside the root
  File.read("/etc/passwd")           # SecurityError: path outside sandbox root - /etc/passwd
end
```

| Option | Default | Meaning |
|--------|---------|---------|
| `root:` | the enclosing root | Confine file access to this directory. It must exist. |
| `writable:` | `false` | Allow file changes, inside the root if one is set. |
| `network:` | the enclosing allow list, or none | A host String, an Array of hosts, `true` (any host), or `false` (none). |
| `safe:` | the current `$SAFE` | Raise `$SAFE` for the block. |

A nested policy can only be tighter than the one around it. Inside a
sandbox, `Fola::Sandbox.run` raises `SecurityError` in these cases:

- It asks for `writable: true` when the enclosing sandbox is read-only.
- It names a `root:` outside the enclosing root.
- It allows a host the enclosing allow list doesn't allow.

A lower `safe:` is ignored: the higher level stays in force.

You can inspect the policy in force with these methods:

| Method | Returns |
|--------|---------|
| `Fola::Sandbox.enabled?` | Whether sandbox mode is on. |
| `Fola::Sandbox.writable?` | Whether files can be changed (`false` at `$SAFE` 2 and up). |
| `Fola::Sandbox.root` | The canonical root directory, or `nil`. |
| `Fola::Sandbox.network` | The allow list as Strings (`[]` means no network), or `nil` when the network is unrestricted. |
| `Fola::Sandbox.allowed_host?(host, port = nil)` | Whether the allow list admits `host`. |
| `Fola::Sandbox.safe_level` | The current `$SAFE`. |

## The filesystem root

With a root set, every path the program uses must resolve inside the root
directory. This applies to reads and to changes, and to all file APIs:
`File`, `Dir`, `FileUtils`, `Pathname`, `Tempfile`, `require`, and
`Dir.chdir`.

Paths are checked after `.`, `..`, and symbolic links are resolved. So
`root/../secret` and a symlink inside the root that points outside it are
both refused. A path that doesn't exist yet, such as a file you are about to
create, is checked through its nearest existing parent directory.

Methods that only ask a question treat a refused path as missing. For
example, `File.exist?` and `File.file?` return `false` for a path outside
the root. They don't raise.

A few places outside the root stay readable so that ordinary programs keep
working:

- **Load path directories** (`-I`, `FOLALIB`) and **the main script's
  directory**. You can look up any file in them, but you can only open `.rb`
  and `.fola` files, and you can't change anything there. This lets
  `require` work while keeping data files next to the script private.
- **Time zone data**: `/etc/localtime` and `/usr/share/zoneinfo`.

## Network allow lists

Each entry in an allow list is one of these:

- A host name: `example.com`.
- A wildcard: `*.example.com` matches any subdomain, and `*` matches any
  host.
- An IP literal: `10.0.0.5`, or `[::1]` for IPv6.

Any entry can add a port, as in `host:port` or `[v6]:port`. Host names are
compared case-insensitively. `localhost` also covers the loopback addresses.

Connections are checked by name and by address:

- A name lookup is allowed only for a listed name.
- A connection, listener, or UDP socket is allowed only for a listed IP
  literal or an address that a listed name resolved to.

So `TCPSocket.new("example.com", 80)` raises `network access denied by
sandbox - example.com` before any DNS query is made. An empty list denies
all network access. Unix domain sockets are denied whenever the network is
restricted.

## Taint checking

A tainted value is data that came from outside the program. The following
values are tainted:

- The values in `ENV`, and the elements of `ARGV`.
- When `$SAFE` is 1 or higher, everything read from files and sockets:
  `File.read`, `File.readlines`, `File.foreach`, `IO#gets`, `IO#readlines`,
  `IO#each_line`, and socket `read`, `recv`, and `gets`.

Taint spreads to values computed from tainted ones. This includes Strings
built with `+` or `*`, the results of String methods (`upcase`, `split`,
`strip`, and so on), and `dup`/`clone` copies.

```ruby
name = ARGV[0]
name.tainted?            # => true
(name + ".txt").tainted? # => true
"literal".tainted?       # => false

obj = Object.new.taint   # mark a value yourself
obj.tainted?             # => true
obj.untaint              # or `trust`; `untrust` is an alias of `taint`
```

When `$SAFE` is 1 or higher, a tainted argument to any of the following
raises `SecurityError: Insecure operation - <operation>`:

- File, `Dir`, and `FileUtils` operations, except pure path arithmetic such
  as `File.basename` and `File.join`.
- `require`, `load`, and `Binding#eval`.
- `Process.spawn` and `exec`.
- Socket constructors.
- SQLite database paths.

To use the data anyway, check it first and then call `untaint` on it:

```ruby
$SAFE = 1
path = ARGV[0]
raise ArgumentError unless path.match?(/\A[\w.-]+\z/)
File.read(path.untaint)
```

## `$SAFE` levels

`$SAFE` is process-wide, as in Ruby 2.6. It starts at 0 (or at the value of
`--safe`). It can be raised but not lowered:

- Assigning a lower level raises `SecurityError: tried to downgrade safe
  level from 2 to 1`.
- A value outside 0 to 4 raises `ArgumentError`.

`Fola::Sandbox.run(safe: n)` raises the level for one block only.

Ruby removed `$SAFE` in 3.0. Fola keeps the idea and defines each level in
terms of the sandbox:

| Level | Adds |
|-------|------|
| 0 | No checks. |
| 1 | Tainted data can't name files, hosts, commands, or code to load. Input read from files and sockets is tainted. |
| 2 | No filesystem changes, processes, native code, or SQLite files. |
| 3 | No network access. `untaint` raises `SecurityError`. |
| 4 | Full sandbox mode. |

## How it is enforced

The checks run below the Ruby methods, in a wrapper around the `std.Io`
that every file, socket, HTTP, and process builtin uses (see
`src/vm/security.zig`). Because of this, a path is judged after it is fully
resolved, and new builtins need to use the wrapper for those checks to apply.

The wrapper refuses an operation with the error the operating system would
have returned. It also records why it refused, and the evaluator reports
that reason as the `SecurityError`. On top of this, the Ruby methods check
the policy up front, so the error message can name the method (for example,
`File.delete`).

The checks have these limits:

- **SQLite, FFI, and native extensions** do their own I/O, which the wrapper
  can't see. Sandbox mode and `$SAFE` 2 and up deny them entirely.
- **Threads** started inside `Fola::Sandbox.run` keep running after the
  block ends, and from then on they run under the outer policy. Join them
  inside the block if they must stay sandboxed.
- **Handles opened earlier** stay usable. A file or socket opened before the
  policy took effect can still be read and written.
- **Taint and String identity**: Strings are tracked by the address of their
  bytes. A slice from the start of a tainted String is tainted too, but a
  slice from the middle isn't. Tainting a String literal taints that literal
  everywhere it is evaluated.
- **WASI** builds confine files through their preopened directories, so they
  skip the root check.
