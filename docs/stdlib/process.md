# Processes, signals and the environment

`Process`, `Process::Status`, `Signal`, `ENV` and `ARGV` are built in and
follow Ruby. They need POSIX: on WASI the ids read as those of a lone root
process and the rest raise `NotImplementedError`. In [sandbox
mode](../security.md), starting, replacing or signalling processes raises
`SecurityError`.

Running a shell command with `system` or backticks isn't supported yet; use
`Process.spawn` and `Process.wait`:

```ruby
pid = Process.spawn("sh", "-c", "exit 7")
Process.wait(pid)
Process.last_status.exitstatus    # => 7
Process.last_status.success?      # => false

pid = Process.spawn({"LANG" => "C"}, "make test", chdir: "/srv/app")
_, status = Process.wait2(pid)

Signal.trap("TERM") { |signo| puts "shutting down" }
ENV.fetch("HOME")                 # => "/home/ada"
```

## Process

| Method | Description |
|---|---|
| `pid`, `ppid` | This process's id and its parent's. |
| `uid`, `euid`, `gid`, `egid` | Real and effective user and group ids. |
| `spawn([env,] command [, args...] [, chdir: dir])` | Start a program and return its pid without waiting. A single String runs through `/bin/sh -c`; several arguments run the program directly. `env` adds variables to the child's environment (`nil` removes one). |
| `fork { }`, `fork` | Fork the interpreter. With a block, the child runs it and exits; without, `fork` returns `nil` in the child and the child's pid in the parent. Refused while other threads are running. |
| `wait(pid = -1, flags = 0)`, `waitpid(...)` | Wait for a child (any child for `-1`) and return its pid; `Process::WNOHANG` returns `nil` at once if none has exited. Sets `Process.last_status`. |
| `wait2(...)`, `waitpid2(...)` | `[pid, Process::Status]`. |
| `last_status` | The `Process::Status` of the last child waited for, or `nil`. |
| `kill(signal, *pids)` | Send a signal (a name like `:TERM`/`"SIGTERM"` or a number; `0` tests that the process exists) and return how many processes were signalled. |
| `exec([env,] command [, args...])` | Replace this process with a program. |
| `exit(status = true)`, `abort(message = nil)` | As `Kernel#exit` and `abort`: run `at_exit`/`ensure` handlers, then exit. |
| `exit!(status = false)` | Exit immediately, skipping handlers. |
| `clock_gettime(clock, unit = :float_second)` | Read a clock: `Process::CLOCK_REALTIME`, `CLOCK_MONOTONIC`, `CLOCK_PROCESS_CPUTIME_ID` or `CLOCK_THREAD_CPUTIME_ID`, in `:float_second`, `:float_millisecond`, `:float_microsecond`, `:second`, `:millisecond`, `:microsecond` or `:nanosecond`. |

Constants: `Process::WNOHANG`, the four clocks above, and
`Process::Status`.

## Process::Status

| Method | Description |
|---|---|
| `pid` | The child's pid. |
| `exited?`, `exitstatus` | Whether it exited normally, and its exit code (`nil` if it didn't exit). |
| `success?` | Whether it exited with status 0 (`nil` if it didn't exit). |
| `signaled?`, `termsig` | Whether a signal terminated it, and which. |
| `stopped?`, `stopsig` | Whether it is stopped, and by which signal. |
| `to_i` | The raw wait status. |
| `==` | Whether two Statuses have the same raw status. |
| `to_s`, `inspect` | `pid 1234 exit 3`; `#<Process::Status: pid 1234 exit 3>`. |

## Signal

| Method | Description |
|---|---|
| `Signal.list` | `{"EXIT" => 0, "HUP" => 1, ...}`, every signal name without `SIG`. |
| `Signal.signame(number)` | The name for a signal number, or `nil`. |
| `Signal.trap(signal, command)`, `Signal.trap(signal) { \|signo\| }`, `Kernel#trap` | Install a handler and return the previous one. `command` is `"IGNORE"` (or `""`, `nil`, `"SIG_IGN"`), `"DEFAULT"` (or `"SIG_DFL"`, `"SYSTEM_DEFAULT"`), or `"EXIT"`. A block runs between statements of the main thread after the signal arrives. `"EXIT"` (signal 0) runs when the program ends. |

## ENV

`ENV` is a Hash-like view of the process environment. Reading and writing
it changes this process's environment, which `Process.spawn` passes on.
Values read from `ENV` are [tainted](../security.md#taint-checking).

| Method | Description |
|---|---|
| `[](name)` | The value, or `nil`. |
| `[]=(name, value)`, `store(name, value)` | Set a variable; assigning `nil` removes it. |
| `fetch(name)`, `fetch(name, default)`, `fetch(name) { \|name\| }` | Like `[]`, raising `KeyError` for a missing name without a default. |
| `delete(name)` | Remove a variable, returning its value (or `nil`). |
| `key?(name)`, `has_key?`, `include?`, `member?` | Whether the variable is set. |
| `update(hash)`, `merge!(hash)` | Set several variables; returns `ENV`. |
| `to_h`, `to_hash` | A Hash copy; changing it doesn't change the environment. |
| `to_s`, `inspect` | `"ENV"`. |

Every other Hash reading method (`keys`, `values`, `length`, `each`,
`any?`, `count`, `value?`, ...) works on `ENV` as on `to_h`.

`ARGV` is an Array of the script's command-line arguments; `$0` and
`$PROGRAM_NAME` name the script.
