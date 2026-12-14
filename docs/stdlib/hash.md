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

- `Hash.new(default)` and default values aren't supported; write
  `h[k] = (h[k] || 0) + 1`.
- Blocks can't destructure a pair nested inside other arguments, as in
  `inject(0) { |sum, (k, v)| }`; take the pair (`|sum, pair|`) and index it.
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
| `slice(*keys)` | A new Hash containing the requested keys that exist. |
| `assoc(key)`, `rassoc(value)` | The first matching key-value pair as an Array, or `nil`. |
| `flatten(depth = 1)` | An Array of alternating keys and values. Depth zero keeps the pairs and larger positive depths flatten nested Arrays. |
| `replace(other)` | Copy the other Hash's entries into the receiver and return it. |
| `keys`, `values` | Arrays of the keys or values, in insertion order. |
| `length`, `size` | The number of entries. |
| `count`, `count { \|key, value\| }` | The number of entries, or of those the block accepts. |
| `empty?` | Whether there are no entries. |
| `delete(key)` | Remove `key` and return its value, or `nil` if it was absent. |
| `clear` | Remove every entry. |
| `merge(*others)`, `merge(*others) { \|key, old, new\| }` | A new Hash with the entries of `others` added in order; for a key in both, the block (if any) picks the value, otherwise the later one wins. |
| `merge!(*others)` | Add the entries of `others` to the receiver, later values winning (a block is ignored). |
| `except(*keys)` | A new Hash without `keys`. |
| `each { \|key, value\| }`, `each_pair` | Yield each entry in insertion order; returns the Hash. A block with one parameter gets the `[key, value]` pair. |
| `select { \|key, value\| }`, `filter`, `reject { \|key, value\| }` | A new Hash of the entries the block accepts (or rejects): `{a: 1, b: 2}.select { \|k, v\| v > 1 } # => {:b=>2}`. |
| `each_key { \|key\| }`, `each_value { \|value\| }` | Yield each key or value. |
| `all?`, `any?`, `none?`, `one?` (with a `\|key, value\|` block) | Whether the block accepts all, any, none, or exactly one entry. Without a block every entry counts as accepted, so `{}.any? # => false` and `{}.all? # => true`. |
| `group_by { \|key, value\| }` | A Hash from each block result to the `[key, value]` pairs that gave it. |
| `to_a` | `[[key, value], ...]` in insertion order. |
| `to_h`, `to_h { \|key, value\| }` | The Hash itself, or a new Hash of the block's `[key, value]` pairs. |
| `to_s`, `inspect` | `"{:a=>1}"`. |

### Enumerable

These act on the `[key, value]` pairs, as on an [Array](array.md) of them;
a block with two parameters gets the key and value, one with a single
parameter the pair.

| Method | Description |
|---|---|
| `map`, `collect`, `flat_map`, `collect_concat`, `filter_map` | An Array of the block's results. |
| `find`, `detect` | The first `[key, value]` pair the block accepts, or `nil`. |
| `find_all`, `partition`, `sort_by`, `min_by`, `max_by` | Pairs, as Arrays: `{a: 2, b: 1}.min_by { \|k, v\| v } # => [:b, 1]`. |
| `sum { \|key, value\| }`, `reduce`, `inject` | Fold the pairs. |
| `each_with_index { \|pair, i\| }`, `each_with_object(memo) { \|pair, memo\| }`, `each_slice(n)`, `each_cons(n)`, `each_entry`, `reverse_each`, `cycle` | Iterate over the pairs. |
| `tally`, `min`, `max`, `minmax`, `sort`, `first`, `take`, `drop`, `take_while`, `drop_while`, `find_index`, `zip`, `uniq`, `chunk_while`, `slice_when`, `grep`, `grep_v`, `entries`, `to_set` | As for Arrays of the pairs. |

Without a block, `each`, `select`, `reject`, `group_by` and the methods
above return an [Enumerator](kernel.md#enumerator):
`{a: 1}.each.to_a # => [[:a, 1]]`.

`==` compares the entries, in any order. Every Hash also answers the
[Object methods](kernel.md#object).
