# Background jobs

`require "fola/jobs"` provides Redis-backed queues and a worker. A job is a
subclass of `Fola::Jobs::Base` with a `perform` method:

```ruby
require "fola/jobs"

Fola::Jobs.redis = Redis.new(url: "redis://127.0.0.1:6379/0")

class EmailJob < Fola::Jobs::Base
  queue_as :mailers

  def perform(address, subject)
    # Send the message here.
  end
end

EmailJob.perform_async("ada@example.com", "Welcome")
```

`queue_as` accepts a String or Symbol and defaults to `default`. Jobs are
stored as JSON in Redis lists named `fola:jobs:queue:<queue>`. Arguments may be
JSON scalars, arrays, or hashes with String keys. `perform_async` and its alias
`perform_later` return the serialized payload. The payload contains `class`,
`queue`, and `args` fields. `Fola::Jobs::Serializer.dump(EmailJob, *args)` and
`Fola::Jobs::Serializer.load(json)` expose the same format.

Run a worker in a separate Fola process after loading the job classes:

```ruby
require "fola/jobs"
# Load the file that defines EmailJob here.
Fola::Jobs.redis = Redis.new(url: "redis://127.0.0.1:6379/0")
Fola::Jobs::Worker.new(queues: [:mailers]).start
```

`Worker#work_once` processes one available job and returns `true`, or returns
`false` when all selected queues are empty. `Worker#start` polls continuously;
`Worker#stop` ends that loop. Queue names are checked in the order passed to
`Worker.new`.

If `perform` raises, the worker puts the payload back at the front of its queue
and raises the exception. A later worker can try it again. Scheduled jobs,
backoff, and dead letter handling are covered by the follow-up jobs work.
