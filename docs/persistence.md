# Persistence

Fola provides `Marshal.dump` and `Marshal.load` for binary round trips of nil,
booleans, integers (including large integers), floats, strings, symbols, arrays,
and hashes. String and symbol hash keys remain distinct. Circular collections
and runtime objects are rejected. Malformed or truncated input raises an error.

```ruby
data = {a: 1, b: [2, 3]}
Marshal.load(Marshal.dump(data)) == data # true
```

`DBM.open(path)` and `SDBM.open(path)` provide string-keyed, string-valued
stores. Both accept a block and close the handle when the block finishes.
Changes to `[]=` and `delete` are saved immediately. `keys`, `fetch`, `key?`,
`length`, and `close` are available.

`PStore.new(path)` stores any Marshal-supported value under a string root name.
Writes and deletes take place inside `transaction`; a successful transaction
saves the roots, while an exception restores the prior in-memory state.
`transaction(true)` is read-only. A transaction block receives the store.

```ruby
store = PStore.new("data.pstore")
store.transaction do |db|
  db["data"] = {a: 1, b: [2, 3]}
end
```

The on-disk format is Fola's versioned `FOLA` binary format. It is not
compatible with Ruby Marshal files or system DBM/SDBM files. Store commits
replace the file through a temporary file; concurrent writers are not locked.
