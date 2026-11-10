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

Besides the calls above, a database has `query` (the same as `execute`),
`get_first_row(sql, *binds)`, `results_as_hash=`, `transaction` without a
block (then `commit` or `rollback`), `transaction_active?`, and `closed?`. A
statement has `bind_params(*binds)` (bind now, execute later with no
arguments), `reset!` (run it again), `column_count`, `columns`, `close`, and
`closed?`.

A failure raises the sqlite3 gem's exception class for SQLite's result code,
with SQLite's message. For example, `SQLite3::SQLException` reads
`near "SELEC": syntax error` and `SQLite3::ConstraintException` reads
`UNIQUE constraint failed: users.name`. `SQLite3::CantOpenException`,
`SQLite3::BusyException`, and the other classes work the same way. Each of
them is a subclass of `SQLite3::Exception`.

## Fola::DB

`require 'fola/db'` loads `Fola::DB`, an ActiveRecord-style ORM over
SQLite. `Fola::DB.connect(path)` opens the connection pool that every model
shares (see [Connection pool](#connection-pool)). You can also hand it an
open database with `Fola::DB.connection = SQLite3::Database.new(path)`.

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
  `read_attribute(name)`, `write_attribute(name, value)`,
  `has_attribute?(name)`, `id`, `id=`, `attributes`, `assign_attributes`,
  and `attributes=` (the same). Assigning `name:` calls the model's own
  `name=` method when it defines one.
- **Persistence:** `save`, `update(attrs)`, `destroy`, `reload`,
  `new_record?`, `persisted?`, and `destroyed?`
- **Dirty tracking:** `changed?`, `changed`, `changes`,
  `<column>_changed?`, `<column>_was`, `<column>_change`,
  `previous_changes`, and `restore_attributes`. Changes are measured against
  the values last loaded or saved. `save` writes only the columns that
  changed. A new record inserts only the columns it set, so the table's
  defaults fill the rest.
- **Equality:** two records are `==` (and `eql?`) when they're persisted
  rows of the same table with the same primary key.
- `inspect` shows the class and every attribute:
  `#<User id: 1, name: "ada">`.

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
- **Reading results:** `to_a` (also `to_ary`, `load` and `records`),
  `each`, `first`, `first(n)`, `last`, `take`, `count`, `exists?`,
  `empty?`, `any?`, `pluck(:a, :b)`, `ids`, `to_sql`, `model` (the model
  class), and `inspect`, which shows the SQL: `#<Fola::DB::Relation SELECT
  * FROM "users">`
- **Bulk writes:** `update_all(attrs)`, `update_all("sql", *binds)`,
  `delete_all`, and `destroy_all`. On a limited relation, these act only on
  the rows that limit selects.
- `new` and `create`, which start from the relation's `column: value`
  conditions
- Any other method, such as `map`, `select`, or `each_with_index`, runs
  on the Array of loaded records.

Values always go to SQLite as bound parameters and never into the SQL text.

### Associations

```ruby
class User < Fola::DB::Model
  has_many :posts, dependent: :destroy
  has_one :profile
end

class Post < Fola::DB::Model
  belongs_to :user
  has_and_belongs_to_many :tags
end

user.posts                     # a relation: Post.where(user_id: user.id)
user.posts.create(title: "Hi") # sets user_id
user.posts << post             # sets post.user_id and saves post
post.user                      # the User, or nil
post.user = other_user         # sets user_id
Post.create(title: "x", user: ada)
Post.where(user: ada)          # where(user_id: ada.id)
post.tags << tag               # adds a row to posts_tags
```

| Declaration                 | Reader returns      | Default class | Default keys                                     |
| --------------------------- | ------------------- | ------------- | ------------------------------------------------ |
| `belongs_to :author`        | a record or `nil`   | `Author`      | `author_id` on this model                        |
| `has_many :posts`           | a relation          | `Post`        | `user_id` on `posts`                             |
| `has_one :profile`          | a record or `nil`   | `Profile`     | `user_id` on `profiles`                          |
| `has_and_belongs_to_many :tags` | a relation      | `Tag`         | `post_id` and `tag_id` on the `posts_tags` table |

The foreign key of `has_many`, `has_one`, and `has_and_belongs_to_many` is
named after the declaring class (`BlogPost` uses `blog_post_id`). The
default join table joins both table names in alphabetical order. You can
override any of these with `class_name:`, `foreign_key:`, `primary_key:`,
`join_table:`, and `association_foreign_key:`. The target class is looked
up when the association is first used, so it can be defined later.

Each association adds more methods to the model:

- `belongs_to :author` adds `author`, `author=`, `build_author(attrs)`, and
  `create_author(attrs)`. `build_author` sets `author_id` only once the
  author is saved.
- `has_one :profile` adds `profile`, `build_profile(attrs)`, and
  `create_profile(attrs)`.
- `has_many :posts` and `has_and_belongs_to_many :posts` add `posts` and
  `post_ids`.

The relation from `has_many` and `has_and_belongs_to_many` refines and
reads like any other relation. It also has methods of its own:

- `<<`, `push`, and `concat` add records. `has_many` sets the record's
  foreign key and saves it. `has_and_belongs_to_many` saves a new record
  and adds a join row.
- `delete(record)` removes one record.
- `clear` removes every record.
- `new`, `build`, and `create` start from the owner's key.
  `has_and_belongs_to_many` adds the join row on `create`.

`belongs_to` validates that the record it points at exists. Pass
`optional: true` to skip that check. `dependent:` on `has_many` and
`has_one` says what destroying the owner does:

- `:destroy` destroys each record.
- `:delete_all` deletes the rows without loading them.
- `:nullify` sets their foreign key to `NULL`.

For `has_many`, it also says what `delete` and `clear` do. Without a
`dependent:` option they nullify. Destroying a record always removes its
`has_and_belongs_to_many` join rows.

### Validations

```ruby
class Account < Fola::DB::Model
  validates :email, presence: true, format: /@/, uniqueness: { scope: :team_id }
  validates :handle, length: { in: 2..20 }
  validates :age, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :plan, inclusion: { in: ["free", "pro"] }
  validate :not_reserved
  validate do |account|
    account.errors.add(:base, "teams of one aren't allowed") if account.team_size == 1
  end

  def not_reserved
    errors.add(:handle, :invalid) if handle == "admin"
  end
end
```

| Validator      | Options                                                       | Message                                    |
| -------------- | ------------------------------------------------------------- | ------------------------------------------ |
| `presence`     | `true`                                                        | can't be blank                             |
| `absence`      | `true`                                                        | must be blank                              |
| `format`       | a Regexp, or `with:` / `without:`                             | is invalid                                 |
| `numericality` | `true`, or `only_integer`, `greater_than`, `greater_than_or_equal_to`, `equal_to`, `less_than`, `less_than_or_equal_to`, `other_than`, `odd`, `even` | is not a number, must be an integer, must be greater than 0, ... |
| `length`       | `minimum`, `maximum`, `is`, `in`/`within` (a Range)            | is too short (minimum is 2 characters), ... |
| `inclusion`    | `in:` an Array or a Range                                      | is not included in the list                |
| `exclusion`    | `in:` an Array or a Range                                      | is reserved                                |
| `uniqueness`   | `true`, or `scope:` with columns that must also match          | has already been taken                     |

Each validator's Hash can also take `message:`, `allow_nil:`, and
`allow_blank:`. Given to `validates` itself, they apply to every validator
in the call. Blank means `nil`, `false`, an empty or all-whitespace String,
or an empty Array or Hash. A validator can check a column, an association,
or any method of the model.

`save`, `update`, and `create` validate first. When a record is invalid,
nothing is written: `save` and `update` return `false`, and `create` returns
the unsaved record. `save!`, `update!`, and `create!` raise
`Fola::DB::RecordInvalid` instead, with a message like
`Validation failed: Email can't be blank`. `save(validate: false)` skips the
validations. `valid?` and `invalid?` run them without saving.

`record.errors` is a `Fola::DB::Errors`. It has these methods:

- `errors[:email]` returns that attribute's messages.
- `full_messages` returns messages like `"Email can't be blank"`. Errors on
  `:base` read as their message alone.
- `full_messages_for(:email)` returns just that attribute's full messages.
- `messages` and `to_h` return `{email: ["can't be blank"]}`.
- `add(:attr, message)` adds an error. The message can be a String or a
  Symbol such as `:blank`, `:invalid`, or `:taken`.
- `each { |attribute, message| }` yields each error.
- `count`, `size`, `any?`/`present?`, `empty?`/`blank?`,
  `include?(:attr)`/`key?`/`has_key?`, `attribute_names`, `to_hash` (as
  `to_h`), `inspect`, and `clear` work as their names say.

### Scopes

A scope names a query that you can reuse. Its block returns a relation,
which refines the relation the scope is called on:

```ruby
class User < Fola::DB::Model
  scope :active do
    where(active: true)
  end
  scope(:older_than) { |age| where("age > ?", age) }
end

User.active.older_than(30).order(:name)
User.where(city: "Nairobi").active
team.users.active              # on an association too
```

The braces form needs parentheses around the name, because `scope :name {
... }` doesn't parse. A scope whose block returns `nil` or `false` leaves the
relation as it is. A class method that returns a relation also chains this
way: `User.where(...).adults` runs `self.adults` and merges in the result.
`relation.merge(other)` adds another relation's conditions, order, limit,
and offset.

### Migrations

A migration subclasses `Fola::DB::Migration` and defines `change`, or `up`
and `down`:

```ruby
class CreatePosts < Fola::DB::Migration
  def change
    create_table :posts do |t|
      t.references :user, foreign_key: true
      t.string :title, null: false, limit: 120
      t.text :body
      t.boolean :published, default: false
      t.timestamps
    end
    add_index :posts, [:user_id, :title], unique: true
  end
end

class AddSlug < Fola::DB::Migration
  self.version = "2026_06_01"
  def change
    add_column :posts, :slug, :string
  end
end

Fola::DB.migrate(CreatePosts, AddSlug)   # => ["CreatePosts", "2026_06_01"]
Fola::DB.migrate(CreatePosts, AddSlug)   # => [] (both already applied)
Fola::DB.rollback(CreatePosts, AddSlug)  # => ["2026_06_01"]
Fola::DB.rollback(CreatePosts, AddSlug, steps: 2)
CreatePosts.migrate(:up)                 # run one, without recording it
```

`Fola::DB.migrate` runs each migration that hasn't been applied yet, in
order. It records each one by its version in the `schema_migrations` table.
The version is the class name unless `self.version =` sets it. `rollback`
reverts the latest applied migrations, one unless you pass `steps:`. Later
in the list counts as newer. Each migration runs in a transaction, so one
that fails leaves no partial changes behind. Models read their columns again
after a migration.

These are the schema statements:

- `create_table :name, id: true, primary_key: :id, force: false,
  if_not_exists: false do |t| ... end`. The table gets an
  `INTEGER PRIMARY KEY AUTOINCREMENT` column unless you pass `id: false`.
  Inside the block:
  - `t.string`, `t.text`, `t.integer`, `t.bigint`, `t.float`, `t.decimal`,
    `t.boolean`, `t.date`, `t.datetime`, `t.time`, `t.binary`, and `t.json`
    add columns. Each takes one or more names and the options `null:`,
    `default:`, `limit:`, `precision:`, `scale:`, and `primary_key:`.
  - `t.column :name, :type, options` adds a column by type name.
  - `t.references :user` adds an indexed `user_id`. Pass `foreign_key:
    true` (or `{to_table: :people}`) for a `REFERENCES` clause, and
    `index: false` to skip the index.
  - `t.timestamps` adds `created_at` and `updated_at`. They are `NOT NULL`
    unless you pass `null: true`.
  - `t.index :column` or `t.index [:a, :b], unique: true` adds an index.
- `drop_table :name, if_exists: true`
- `add_column :table, :column, :type, options` and
  `remove_column :table, :column`. `remove_column` drops the column's
  indexes first, because SQLite won't drop an indexed column.
- `rename_column :table, :old, :new` and `rename_table :old, :new`
- `add_index :table, :column_or_columns, unique:, name:` and
  `remove_index :table, :column`, `remove_index :table, column: ...`, or
  `remove_index :table, name: "..."`. An index is named
  `index_<table>_on_<columns>` by default.
- `add_reference :table, :user, foreign_key: true`
- `execute(sql, *binds)`
- `table_exists?`, `column_exists?`, `index_exists?`, and `reverting?`

To migrate `change` down, Fola runs its statements in reverse, each
replaced by its inverse:

| Statement            | Inverse                                    |
| -------------------- | ------------------------------------------ |
| `create_table`       | `drop_table`                               |
| `add_column`         | `remove_column`                            |
| `add_index`          | `remove_index`                             |
| `add_reference`      | `remove_column`                            |
| `rename_column`      | `rename_column` back                       |
| `rename_table`       | `rename_table` back                        |
| `remove_column`      | `add_column` (needs the type)              |
| `drop_table`         | `create_table` (needs the block)           |
| `remove_index`       | `add_index` (needs the column)             |

`execute`, and any statement whose inverse lacks what it needs, raise
`Fola::DB::IrreversibleMigration`. Use `up` and `down` for those.

When a table has `created_at` or `updated_at` columns, saving a model fills
them with the current UTC time as `"YYYY-MM-DD HH:MM:SS"`. `created_at` is
filled on insert. `updated_at` is filled on every save that changes
something. A value that you set yourself is kept.

### Connection pool

`Fola::DB.connect(path, pool: 5, checkout_timeout: 5)` makes a pool of up to
`pool` connections to `path`. The pool opens connections only as they're
needed. Each thread leases its own connection the first time it queries,
and keeps it until it returns it. When every connection is leased, a
checkout waits up to `checkout_timeout` seconds for another thread to check
one in, then raises `Fola::DB::ConnectionTimeoutError`. A connection leased
to a thread that has finished goes back to the pool when the pool runs
short. An in-memory database (`":memory:"`) exists only inside its one
connection, so its pool holds a single connection.

```ruby
Fola::DB.connect("app.db", pool: 5)
Fola::DB.with_connection { |db| ... }  # this thread's connection, or one leased for the block
Fola::DB.release_connection            # return this thread's connection
Fola::DB.pool.stat                     # => {size: 5, connections: 2, busy: 1, idle: 1, checkout_timeout: 5}
conn = Fola::DB.pool.checkout          # lease one outside the per-thread scheme...
Fola::DB.pool.checkin(conn)            # ...and give it back
```

`Fola::DB.connection` is the calling thread's connection. `connect` returns
the pool, and `Fola::DB.pool` reads it later. The pool also has `size`,
`checkout_timeout`, `connection`, `with_connection`, `release_connection`,
`connected?`, `disconnect`, and `inspect`. Threads in Fola share an interpreter lock,
so SQLite doesn't wait out a lock that another thread holds. A write that
conflicts with another connection's open transaction raises
`SQLite3::BusyException` right away.

### Errors

- `Fola::DB::ConnectionNotEstablished`: there is no connection.
- `Fola::DB::RecordNotFound`: `find`, `find_by!`, or `reload` found no
  record.
- `Fola::DB::UnknownAttributeError`: the record has no column by that name.
- `Fola::DB::RecordInvalid`: `save!`, `create!`, or `update!` found the
  record invalid.
- `Fola::DB::ConnectionTimeoutError`: no connection became free in time.
- `Fola::DB::IrreversibleMigration`: a `change` migration can't run down.

All of them are subclasses of `Fola::DB::Error`. A database failure raises
its `SQLite3::` exception.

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
