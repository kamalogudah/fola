# Hash

A Hash maps keys to values and remembers insertion order. Keys can be
Symbols, Strings, Integers, Floats, `true`, `false` or `nil`; a Symbol key
and a String key with the same name are different keys. Like Arrays,
Hashes are shared by reference.

```ruby
h = {name: "Ada", "lang" => "Fola", 1 => :one}
h[:name]                       # => "Ada"
h[:missing]                    # => nil
h[:year] = 1843
h.keys                         # => [:name, "lang", 1, :year]
h.fetch(:missing, "default")   # => "default"
h.dig(:name)                   # => "Ada"
{a: 1}.merge({a: 2}) { |key, old, new| old + new }  # => {:a=>3}
```

Differences from Ruby to be aware of:

- `map`, `select`, `reject`, `sort_by`, `min_by` and other Enumerable
  methods not listed below aren't implemented for Hashes yet. Iterate with
  `each` (or `to_a`) and build the result: `out = {}; h.each { |k, v| out[k]
  = v * 2 if v > 1 }`.
- `Hash.new(default)` and default values aren't supported; write
  `h[k] = (h[k] || 0) + 1`.
- A block with one parameter receives the key, not a `[key, value]` pair.
- `to_h` with a block ignores the block.
- Objects can't be keys, only the scalar types above.

## Methods

| Method | Description |
|---|---|
| `[](key)` | The value for `key`, or `nil`. |
| `[]=(key, value)` | Store `value` under `key` (added at the end if new). |
| `fetch(key)`, `fetch(key, default)`, `fetch(key) { \|key\| }` | Like `[]`, but a missing key raises `KeyError` unless a default or block is given. |
| `dig(key, *keys)` | Follow `key` and then each further key (or Array index) through nested Hashes and Arrays; `nil` as soon as one is missing. |
| `key?(key)`, `has_key?(key)` | Whether `key` is present. |
| `value?(value)`, `has_value?(value)` | Whether any value `==` `value`. |
| `keys`, `values` | Arrays of the keys or values, in insertion order. |
| `length`, `size` | The number of entries. |
| `count`, `count { \|key, value\| }` | The number of entries, or of those the block accepts. |
| `empty?` | Whether there are no entries. |
| `delete(key)` | Remove `key` and return its value, or `nil` if it was absent. |
| `clear` | Remove every entry. |
| `merge(*others)`, `merge(*others) { \|key, old, new\| }` | A new Hash with the entries of `others` added in order; for a key in both, the block (if any) picks the value, otherwise the later one wins. |
| `merge!(*others)` | Add the entries of `others` to the receiver, later values winning (a block is ignored). |
| `except(*keys)` | A new Hash without `keys`. |
| `each { \|key, value\| }` | Yield each entry in insertion order; returns the Hash. |
| `each_key { \|key\| }`, `each_value { \|value\| }` | Yield each key or value. |
| `all?`, `any?`, `none?`, `one?` (with a `\|key, value\|` block) | Whether the block accepts all, any, none, or exactly one entry. Without a block every entry counts as accepted, so `{}.any? # => false` and `{}.all? # => true`. |
| `group_by { \|key, value\| }` | A Hash from each block result to the `[key, value]` pairs that gave it. |
| `to_a` | `[[key, value], ...]` in insertion order. |
| `to_h` | The Hash itself. |

`==` compares the entries, in any order. Every Hash also answers the
[Object methods](kernel.md#object).
