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

## Fola::DB

`require 'fola/db'` loads `Fola::DB`, an ActiveRecord-style ORM over
SQLite. Every model shares one connection, opened with
`Fola::DB.connect(path)`. You can also hand it an open database with
`Fola::DB.connection = SQLite3::Database.new(path)`.

```ruby
require 'fola/db'
Fola::DB.connect("app.db")
Fola::DB.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, age INTEGER)")

class User < Fola::DB::Model
  def self.adults
    where("age >= ?", 18)
  end
end

ada = User.create(name: "ada", age: 36)
User.where(name: "ada").order(age: :desc).limit(10).to_a
User.find(ada.id).update(age: 37)
```

A model maps to the pluralized, snake_case form of its class name, so
`BlogPost` uses `blog_posts`. Set `self.table_name = "..."` or
`self.primary_key = "..."` in the class body to override either one. The
primary key defaults to `id`. Columns are read from the table the first
time they're needed, and `reset_column_information` reads them again.
A column declared `BOOLEAN` reads back as `true` or `false`.

Class methods:

- **Building and saving records:** `new(attrs) { |record| }`, `create`
- **Finding records:** `find(id)`, `find(id, ...)`, `find_by(attrs)`,
  `find_by!`, and `all`
- **Reading the table:** `table_name`, `primary_key`, `column_names`
- **Everything a relation answers,** starting from `all`

Records have these methods:

- **Attributes:** a reader and writer for each column, `[]`, `[]=`,
  `attributes`, and `assign_attributes`. Assigning `name:` calls the
  model's own `name=` method when it defines one.
- **Persistence:** `save`, `update(attrs)`, `destroy`, `reload`,
  `new_record?`, `persisted?`, and `destroyed?`
- **Dirty tracking:** `changed?`, `changed`, `changes`,
  `<column>_changed?`, `<column>_was`, `<column>_change`,
  `previous_changes`, and `restore_attributes`. Changes are measured against
  the values last loaded or saved. `save` writes only the columns that
  changed. A new record inserts only the columns it set, so the table's
  defaults fill the rest.
- **Equality:** two records are `==` when they're persisted rows of the
  same table with the same primary key.

A model's own methods take precedence over all of these.

`Fola::DB::Relation` is an immutable, lazy query. Each refining method
returns a new relation, and SQL runs only when you read results:

- `where(name: "ada")`, `where(id: [1, 2])`, `where(age: 18..65)`, and
  `where(city: nil)`
- `where("age > ?", 18)`, `where("age > :min", min: 18)`, and
  `where("id IN (?)", [1, 2])`
- `where.not(...)`, which negates each condition
- `order(:name)`, `order(age: :desc)`, `order("name DESC")`, and `reorder`
- `limit(n)` and `offset(n)`, where `nil` removes either one
- **Reading results:** `to_a`, `each`, `first`, `first(n)`, `last`,
  `take`, `count`, `exists?`, `empty?`, `any?`, `pluck(:a, :b)`, `ids`,
  and `to_sql`
- **Bulk writes:** `update_all(attrs)`, `update_all("sql", *binds)`,
  `delete_all`, and `destroy_all`. On a limited relation, these act only on
  the rows that limit selects.
- `new` and `create`, which start from the relation's `column: value`
  conditions
- Any other method, such as `map`, `select`, or `each_with_index`, runs
  on the Array of loaded records.

Values always go to SQLite as bound parameters and never into the SQL text.
These are the errors you can hit:

- `Fola::DB::ConnectionNotEstablished`: there is no connection.
- `Fola::DB::RecordNotFound`: `find`, `find_by!`, or `reload` found no
  record.
- `Fola::DB::UnknownAttributeError`: the record has no column by that name.

All three are subclasses of `Fola::DB::Error`. A database failure raises its
`SQLite3::` exception.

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
