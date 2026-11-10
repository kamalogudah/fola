# Logging and observability

`require 'fola/logger'` loads four builtin modules:

- `Fola::Logger` writes structured log entries.
- `Fola::Telemetry` records OpenTelemetry traces.
- `Fola::Metrics` collects counters, gauges, and histograms.
- `Fola::Health` runs health checks.

`fola/telemetry`, `fola/metrics`, and `fola/health` are aliases for the same
feature.

## Structured logging

```ruby
require 'fola/logger'

logger = Fola::Logger.new("myapp")
logger.info "Starting up", version: "1.0.0", env: "production"
# {"timestamp":"2024-01-15T10:30:00Z","level":"INFO","message":"Starting up","version":"1.0.0","env":"production"}
```

Each entry is one line of JSON. It starts with `timestamp` (UTC, ISO 8601),
`level`, and `message`, followed by the logger's own fields and then the
call's fields. A field can't replace `timestamp`, `level`, or `message`.
`logger.info(event: "signup")` logs fields with a `null` message. An
exception passed as the message or as a field value is written as
`{"class": ..., "message": ...}`:

```ruby
rescue => e
  logger.error e, user_id: 7
```

`Fola::Logger.new(name = nil, **options)` accepts these options:

| Option       | Default   | Meaning                                                |
|--------------|-----------|--------------------------------------------------------|
| `output:`    | `:stdout` | `:stdout` or a file path, which is appended to         |
| `level:`     | global    | The minimum level this logger writes                   |
| `format:`    | `:json`   | `:json`, or `:text` for `TIME LEVEL name: message k=v` |
| `fields:`    | `{}`      | Fields added to every entry                            |
| `precision:` | `0`       | Fractional digits on the timestamp (0 to 9)            |
| `max_size:`  | none      | Rotate the file before it grows past this many bytes   |
| `max_files:` | `5`       | Rotated files kept (`app.log.1` to `app.log.5`)        |

An unknown option raises `ArgumentError`.

`logger.with(request_id: id)` returns a child logger. The child shares the
parent's output and settings, and its fields are merged into every entry.

### Levels

The levels are `debug`, `info`, `warn`, `error`, and `fatal`. Each has a
method that returns `true` when the entry is written and `false` when the
level filters it out. `debug?`, `info?`, `warn?`, `error?`, and `fatal?`
report whether a level is enabled. `log(level, message, **fields)`, also named `add`, takes the level
as a Symbol, a String, or Ruby `Logger`'s 0 to 4.

A block is called only when the entry will be written, so it can build an
expensive message:

```ruby
logger.debug { "cache state: #{cache.dump}" }
```

`Fola::Logger.level` is the global default. It starts from the
`FOLA_LOG_LEVEL` environment variable (`warning` is accepted as `warn`) and
falls back to `info`. A logger made without `level:` follows the global
default, including later changes to `Fola::Logger.level =`.
`logger.level = nil` makes a logger follow the global default again.

### Rotation

With `max_size:`, a write that would push the file past the limit first
rotates it. `app.log` moves to `app.log.1`, `app.log.1` moves to `app.log.2`,
and so on. The oldest file past `max_files:` is deleted. An entry larger than
`max_size` still goes into a fresh file. `logger.rotate` rotates the file
immediately. The file is opened for each entry, so external tools such as
logrotate can also move it, and `logger.close` (kept for Ruby `Logger`
compatibility) has nothing to do.

## Tracing with OpenTelemetry

```ruby
Fola::Telemetry.configure(service_name: "shop", endpoint: "http://localhost:4318")
tracer = Fola::Telemetry.tracer("checkout", version: "1.2")

tracer.in_span("place order", kind: :server, attributes: {"order.id" => 42}) do |span|
  logger.info "charging card"          # has trace_id and span_id fields
  tracer.in_span("charge") { |child| child.add_event("authorized") }
end
```

`in_span` makes its span the current span, so spans opened inside it become
its children. The block's value is returned. If the block raises, the span
records an `exception` event with `exception.type` and `exception.message`.
Its status is set to `:error`, it is ended, and the exception propagates.
While a span is current, every log entry gets `trace_id` and `span_id`
fields, which connects logs to traces.

`start_span(name, **options)` creates a span without making it current. Call
`span.finish` to end it. Both methods accept these options:

- `attributes:` takes a Hash. Values may be Strings, Symbols, numbers,
  booleans, or Arrays of those.
- `kind:` is one of `:internal` (the default), `:server`, `:client`,
  `:producer`, or `:consumer`.
- `parent:` sets the parent explicitly. It takes a Span, or an incoming W3C
  `traceparent` header to continue a remote trace. `parent: nil` starts a
  new trace.

`Fola::Telemetry.current_span` is the innermost span in progress on this
thread, or `nil`. `Fola::Telemetry.traceparent` returns the header for the
current span, for propagation on outgoing requests.

A span has these methods:

- Identity and timing: `trace_id`, `span_id`, `parent_span_id`, `name`,
  `kind`, `duration`, `start_time_unix_nano`, `end_time_unix_nano` (`nil`
  until it ends), `finished?`, and `recording?` (not yet ended).
- Recording: `set_attribute(key, value)` (also `span[key] = value`),
  `add_attributes(hash)`, `add_event(name, attributes: {})`,
  `record_exception(e)`, and `set_status(:ok | :error | :unset, message)`
  (also `span.status = :ok`).
- Inspection: `attributes`, `events`, `status`, `status_message`, and `to_h`.

Once a span has ended, further changes are ignored.

### Exporters

Choose an exporter with `configure(exporter: ...)`:

- `:memory` (the default) keeps finished spans for
  `Fola::Telemetry.finished_spans`.
- `:otlp` POSTs OTLP/JSON to `<endpoint>/v1/traces` whenever a local root
  span ends. Setting `endpoint:` selects this exporter. `headers:` adds
  request headers, such as an API key.
- `:stdout` prints each finished span as one line of JSON.
- `:none` drops spans.

The standard environment variables `OTEL_SERVICE_NAME`,
`OTEL_EXPORTER_OTLP_ENDPOINT`, and `OTEL_TRACES_EXPORTER` (`otlp`, `console`,
or `none`) set the defaults.

An automatic export never raises into traced code. If it fails, the spans
stay buffered (up to 2048) and `Fola::Telemetry.last_export_error` records
why. `Fola::Telemetry.flush` retries and raises
`Fola::Telemetry::ExportError` if the export fails again.
`Fola::Telemetry.to_otlp(spans = finished_spans)` returns the request body
without sending it, and `Fola::Telemetry.reset` clears all state.

Spans are sent synchronously over HTTP, not protobuf or gRPC. The current
span is tracked per process, not per thread.

## Metrics

```ruby
requests = Fola::Metrics.counter(:http_requests_total, "Requests served")
requests.increment(labels: {method: "GET", code: 200})

depth = Fola::Metrics.gauge(:queue_depth, "Jobs waiting")
depth.set 12
depth.decrement

latency = Fola::Metrics.histogram(:request_seconds, "Latency", buckets: [0.1, 0.5, 1])
latency.time(labels: {route: "/"}) { handle(request) }

puts Fola::Metrics.to_prometheus
```

Registering a name a second time returns the existing metric. Registering it
as a different type raises `ArgumentError`. Every metric has `name` and
`help` (its description), and the types add these methods:

- Counters: `increment(by = 1)` (also `inc`) and `value`. A counter raises
  `ArgumentError` if asked to decrease.
- Gauges: `set`, `increment`, `decrement` (also `dec`), and `value`.
- Histograms: `observe(value)`, `time { }` (which records the block's
  duration in seconds and returns its value), `count`, `sum`, and `buckets`.
  Without `buckets:`, histograms use the Prometheus client defaults, 5ms to
  10s.

Every method accepts `labels: {name => value}`. Label order doesn't matter.
Histograms reserve the `le` label. `Fola::Metrics[name]`,
`Fola::Metrics.names`, and `Fola::Metrics.reset` manage the registry.

`Fola::Metrics.to_prometheus` returns the Prometheus text exposition format,
version 0.0.4. A metric with no samples yet is reported at zero.

## Health checks

```ruby
Fola::Health.check(:database) { DB.connection.execute("SELECT 1") }
Fola::Health.check(:cache, critical: false) { Fola::Jobs.redis.ping == "PONG" }

Fola::Health.status
# {"status"=>"degraded", "checks"=>{"database"=>{"status"=>"ok", "duration_ms"=>0.4},
#   "cache"=>{"status"=>"error", "error"=>"Errno::ECONNREFUSED: ...", "critical"=>false, "duration_ms"=>1.2}}}
```

A check passes when its block returns a truthy value. It fails when the
block returns `false` or `nil` (reported as `check failed`) or raises
(reported with the exception's class and message). The overall status is
`ok` when every check passes. It is `degraded` when only `critical: false`
checks fail, and `error` when any critical check fails. `healthy?` is false
only for `error`.

Registering a name again replaces that check. `checks`, `remove(name)`, and
`reset` manage the list, and `to_json` returns the report as JSON.

## HTTP endpoints

`Fola::Health.response` and `Fola::Metrics.response` return Rack responses.
The health response is a 200 or 503 JSON report. The metrics response is the
Prometheus text with its content type. Mount them on a router:

```ruby
require 'fola/web'
require 'fola/logger'

app = Fola::Web::Router.new do
  get("/livez")   { "ok" }                   # liveness: the process answers
  get("/readyz")  { Fola::Health.response }  # readiness: dependencies are up
  get("/metrics") { Fola::Metrics.response }
end
```

`Fola::Health` and `Fola::Metrics` are also Rack apps themselves:
`Fola::Web.call(Fola::Health, env)` and
`Fola::Web::Builder.new.run(Fola::Metrics)` both work. Restrict access to the metrics endpoint if it is exposed beyond
an internal network.
