# Concurrency

The VM and the tree walker both implement threads, fibers and experimental
actors. Their behavior can differ. In particular, the
[thread and collection fixture](../tests/parity/threads_with_builtins.fola)
has produced a VM `TypeError` while the evaluator completed.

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
a `sleep`), `run` (`wakeup`, then `Thread.pass`), and `to_s`/`inspect`
(`#<Thread:0x7d7e6b640000 run>`) are available, as are `Thread.current`,
`Thread.main`, `Thread.list` (live threads), and `Thread.pass`.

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

## ConditionVariable

`ConditionVariable.new` pairs with a `Mutex`. `cv.wait(mutex)` releases the
mutex, sleeps until signalled, and takes the mutex again before returning.
`cv.signal` wakes one waiting thread and `cv.broadcast` wakes all of them.

```ruby
m = Mutex.new
cv = ConditionVariable.new
worker = Thread.new do
  m.lock
  cv.wait(m)          # m is held again here
  m.unlock
  :woken
end
Thread.pass until worker.status == "sleep"
cv.signal
worker.value          # => :woken
```

## Queue and SizedQueue

`Queue.new` is a thread-safe FIFO. `push(item)` (also `enq`) adds to the
back (the `<<` operator isn't supported on queues yet); `pop` (also `shift` and `deq`) takes from the front, sleeping
while the queue is empty. `pop(true)` doesn't wait: it raises
`ThreadError` ("queue empty") instead. `size`/`length` and `empty?` report
on it.

`SizedQueue.new(max)` holds at most `max` items (a positive Integer, else
`ArgumentError`): `push` sleeps while it is full, and `push(item, true)`
raises `ThreadError` ("queue full") instead. `max` reads the limit.

```ruby
jobs = SizedQueue.new(10)
workers = 3.times.map { Thread.new { while (job = jobs.pop) != :stop; run(job); end } }
items.each { |job| jobs.push(job) }
3.times { jobs.push(:stop) }
workers.each(&:join)
```

## Fiber

`Fiber.new { |*args| ... }` is a coroutine. `fiber.resume(*args)` runs it
until it calls `Fiber.yield(*values)` or finishes; `resume` returns the
yielded values (one value, or an Array of several) or the block's result,
and the next `resume`'s arguments become `Fiber.yield`'s return value.
`alive?` is false once the block has finished.

```ruby
fiber = Fiber.new do |a, b|
  x = Fiber.yield(a, b)
  Fiber.yield(x * 2)
  42
end
fiber.resume(3, 4)   # => [3, 4]
fiber.resume(9)      # => 18
fiber.resume         # => 42
fiber.alive?         # => false
```

Resuming a finished fiber raises `FiberError` ("dead fiber called"), and
so does `Fiber.yield` outside a fiber. A fiber runs on its own thread
under the GIL but reports the thread that resumed it as `Thread.current`.

## Ractor (actors)

`Ractor.new(*args) { |*args| ... }` (also `Actor`) runs a block in an
isolated actor with its own scope: the block sees only its arguments, not
the surrounding local variables, so state is shared by passing messages.

| Method | Description |
|---|---|
| `ractor.send(message)`, `ractor << message` | Put a message in the actor's mailbox. |
| `Ractor.receive` | (Inside an actor) Wait for the next message. |
| `Ractor.yield(value)` | (Inside an actor) Hand `value` to the next `take`, waiting for it. |
| `ractor.take` | Wait for the next yielded value, or the block's result once it ends. |
| `ractor.alive?` | Whether the actor is still running. |
| `Ractor.current` | (Inside an actor) The current actor; outside one it raises. |

```ruby
r = Ractor.new(10) { |base| base + Ractor.receive }
r.send(5)
r.take               # => 15
```

Values cross between actors by copy. Avoid capturing outer locals.
Isolation violations can abort the program. Even a simple
`p Actor.new { 42 }.take` has crashed the VM in testing.

## Limitations

- Blocking I/O (sockets, `Process.wait`, reading files) keeps the GIL, so
  it stalls every thread until it returns.
- There is no deadlock detection: a program whose threads all wait on each
  other hangs instead of raising.
- Do not rely on `ensure` during forced thread termination. Prefer
  cooperative shutdown and join workers before exiting.
- `yield` inside a thread's block, from a method that has since returned,
  is not supported.
