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
`perform_later` return the serialized payload. Enqueued payloads contain
`class`, `queue`, `args`, `id`, and `retry_count` fields.
`Fola::Jobs::Serializer.dump(EmailJob, *args)` creates a payload with the first
three fields, and `Fola::Jobs::Serializer.load(json)` parses either form.

Schedule jobs with `perform_in(seconds, *args)` or `perform_at(time, *args)`.
`perform_at` accepts a `Time` or Unix timestamp in seconds. Both methods
return the serialized payload, as `perform_async` does.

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

If `perform` raises, the worker increments `retry_count` and retries after
1, 2, 4, then 8 seconds. The default limit is three retries; set another
limit with `retry_limit 5` in the job class. After the final attempt, the
payload moves to `fola:jobs:dead:<queue>` with a `last_error` field.
`work_once` returns `true` when it handles an attempt, including a failure.

`Fola::Jobs.stats(:mailers)` returns `queued`, `scheduled`, `processed`,
`failed` (attempts), and `dead` counts for one queue. The HTML dashboard
can be mounted with the web router:

```ruby
require "fola/web"
get "/jobs" do
  content_type "text/html"
  Fola::Jobs.dashboard(:mailers)
end
```

The dashboard refreshes every ten seconds and lists recent dead jobs.
Restrict access to the route if it is exposed beyond an internal network.
