# Concurrency

Fola runs each `Thread` on its own OS thread. The evaluator is not
thread-safe, so threads take turns holding a global interpreter lock (the
GIL), as in CRuby: only one thread evaluates Fola code at a time, but
threads that `sleep`, `join`, or wait for a `Mutex` don't hold it.

```ruby
mutex = Mutex.new
count = 0
threads = 10.times.map do
  Thread.new do
    mutex.synchronize { count += 1 }
  end
end
threads.each(&:join)
puts count == 10 # true
```

## Threads

`Thread.new(*args) { |*args| ... }` (or `start`/`fork`) starts a thread
running the block. `join(limit = nil)` waits for it to finish and returns
the thread, or `nil` if `limit` seconds pass first; `value` waits and
returns the block's value. If the block raised, both re-raise its
exception. A `return` in the block ends the thread with that value.

`kill` (`terminate`, `exit`) stops a thread at its next step, or at once if
it's blocked; `Thread.exit` stops the current one. `status` is `"run"`,
`"sleep"` (blocked), `"aborting"`, `false` (finished or killed), or `nil`
(ended by an exception). `alive?`, `stop?`, `name`/`name=`, `wakeup` (ends
a `sleep`), and `run` (`wakeup`, then `Thread.pass`) are available, as are
`Thread.current`, `Thread.main`, `Thread.list` (live threads), and
`Thread.pass`.

`Thread#[]`/`[]=`/`key?`/`keys` hold thread-local values by Symbol or
String name (assigning `nil` removes one), and so do
`thread_variable_get`/`thread_variable_set`/`thread_variable?`/
`thread_variables`, in a separate table.

`sleep(duration = nil)` blocks the current thread for `duration` seconds,
or until another thread calls `wakeup`, and returns the whole seconds
slept.

## Mutex

`Mutex.new` (also `Thread::Mutex`) supports `lock`, `unlock`, `try_lock`,
`locked?`, `owned?`, and `synchronize { ... }`, which releases the lock
however the block ends. Locking a mutex the current thread holds, or
unlocking one it doesn't, raises `ThreadError`. A thread that dies holding
a mutex releases it.

## Scheduling

Threads get the GIL in the order they ask for it. A thread that keeps
evaluating without blocking hands the GIL on after a fixed number of
evaluated nodes whenever another thread is waiting, so a busy loop can't
starve the others. Because that can happen between any two nodes,
`count += 1` (a read, then a write) isn't atomic: guard shared state with a
`Mutex`.

When the main program ends, threads still running are killed and waited
for.

## Limitations

- Blocking I/O (sockets, `Process.wait`, reading files) keeps the GIL, so
  it stalls every thread until it returns.
- There is no deadlock detection: a program whose threads all wait on each
  other hangs instead of raising.
- A killed thread doesn't run `ensure` clauses (the evaluator has none
  yet); `Mutex#synchronize` still releases its lock.
- `yield` inside a thread's block, from a method that has since returned,
  is not supported.
