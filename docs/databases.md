# Databases

Fola has two built-in database clients: SQLite through C FFI and Redis over
TCP. Neither one needs a gem. Run `require "sqlite3"` or `require "redis"`
to load one, the same way as in Ruby.

## SQLite

The `SQLite3` classes follow the sqlite3 gem. Fola loads the system's
`libsqlite3` at runtime with `dlopen`. It tries `libsqlite3.so.0`, then
`libsqlite3.so`, and on macOS `libsqlite3.dylib`. Building Fola does not need
SQLite's headers or library. A script on a host without the library raises
`SQLite3::Exception` ("libsqlite3 could not be loaded") when it opens a
database.

```ruby
require "sqlite3"

db = SQLite3::Database.new("app.db")          # or ":memory:"
db.execute_batch("CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY, name TEXT UNIQUE, age INTEGER);")

db.execute("INSERT INTO users (name, age) VALUES (?, ?)", "ada", 36)
db.execute("INSERT INTO users (name, age) VALUES (?, ?)", ["bob", 41])
db.execute("UPDATE users SET age = :age WHERE name = :name", {age: 37, name: "ada"})
db.last_insert_row_id   # => 2
db.changes              # => 1

db.execute("SELECT name, age FROM users")       # => [["ada", 37], ["bob", 41]]
db.execute("SELECT name FROM users") { |row| p row }
db.get_first_value("SELECT count(*) FROM users") # => 2

stmt = db.prepare("SELECT name FROM users WHERE age > ?")
stmt.execute(40)        # => [["bob"]]
stmt.close

db.results_as_hash = true
db.execute("SELECT name FROM users WHERE id = 1") # => [{"name"=>"ada"}]

db.transaction do |t|
  t.execute("DELETE FROM users WHERE name = ?", "bob")
end                     # committed; a raise inside rolls back

db.close
```

Binds can be positional arguments, a single Array, or a Hash of named
parameters. A Hash key `name` binds `:name`, `@name`, or `$name`, and an
Integer key binds by position. Values map as follows:

| Ruby                      | SQLite                   |
| ------------------------- | ------------------------ |
| Integer                   | INTEGER                  |
| Float                     | REAL                     |
| String, Symbol            | TEXT                     |
| `nil`                     | NULL                     |
| `true` / `false`          | INTEGER `1` / `0`        |

Rows come back with INTEGER, REAL, and NULL mapped to Integer, Float, and
`nil`. TEXT and BLOB both come back as String.

`SQLite3::Database.new(path, readonly: true, results_as_hash: true)` takes
options. With a block, it yields the database and closes it when the block
finishes. `prepare` also takes a block, and closes the statement afterwards.

A failure raises the sqlite3 gem's exception class for SQLite's result code,
with SQLite's message. For example, `SQLite3::SQLException` reads
`near "SELEC": syntax error` and `SQLite3::ConstraintException` reads
`UNIQUE constraint failed: users.name`. `SQLite3::CantOpenException`,
`SQLite3::BusyException`, and the other classes work the same way. Each of
them is a subclass of `SQLite3::Exception`.

## Redis

`Redis` follows redis-rb and speaks RESP2 to the server.

```ruby
require "redis"

redis = Redis.new(host: "127.0.0.1", port: 6379, db: 0, password: nil)
redis = Redis.new(url: "redis://:secret@cache.local:6380/1")

redis.set("name", "fola")            # => "OK"
redis.set("lock", "1", nx: true, ex: 30) # => true or false
redis.get("name")                    # => "fola"
redis.get("missing")                 # => nil
redis.del("name", "lock")            # => 2
redis.lpush("queue", ["b", "a"])     # => 2
redis.rpush("queue", "c")            # => 3
redis.lrange("queue", 0, -1)         # => ["a", "b", "c"]
redis.call("HSET", "h", "f", "v")    # any command; the raw reply
redis.close
```

Fola also supports `mget`, `exists`, `exists?`, `incr`, `decr`, `incrby`,
`decrby`, `expire`, `ttl`, `keys`, `lpop`, `rpop`, `llen`, `ping`, `echo`,
`select`, `dbsize`, `flushdb`, `connected?`, `quit`, and `disconnect!`.
Arguments are sent in `to_s` form, and Array arguments are flattened.

`Redis.new` does not connect. The first command opens the connection, then
sends `AUTH` and `SELECT` if a password or database is configured. After
`close` or a lost connection, the next command reconnects. Explicit options
override the matching parts of `url:`.

Errors use redis-rb's classes:

| Exception                   | Raised when                                             |
| --------------------------- | ------------------------------------------------------- |
| `Redis::CannotConnectError` | the server can't be reached ("Error connecting to Redis on host:port (Errno::ECONNREFUSED)") |
| `Redis::ConnectionError`    | the connection drops during a command ("Connection lost (EOF)") |
| `Redis::CommandError`       | the server returns an error reply (`WRONGTYPE ...`, `NOAUTH ...`) |
| `Redis::ProtocolError`      | the server's reply is not valid RESP                    |

All four inherit from `Redis::BaseError`. The two connection errors also go
through `Redis::BaseConnectionError`. Reads block until the reply arrives,
because timeouts are not enforced. Pipelining, pub/sub, and TLS are not
supported.

## Errors in scripts

The tree-walking evaluator does not support `begin`/`rescue` yet. Any of the
exceptions above ends the script with the exception's class and message.
