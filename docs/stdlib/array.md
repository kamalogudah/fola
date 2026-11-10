# Array

An Array is an ordered, growable list of any values. Arrays have reference
semantics as in Ruby: assigning one to a second variable shares it, and
mutating methods (`push`, `sort!`, `[]=`, ...) are seen through every
reference.

```ruby
a = [3, 1, 2]
a.push(4)                 # => [3, 1, 2, 4]
a.sort                    # => [1, 2, 3, 4]
a.map { |x| x * 10 }      # => [30, 10, 20, 40]
a.select(&:odd?)          # => [3, 1]
a.inject { |s, x| s + x } # => 10
a.group_by(&:odd?)        # => {true=>[3, 1], false=>[2, 4]}
[[1, 2], [3, 4]].transpose  # => [[1, 3], [2, 4]]
```

Differences from Ruby to be aware of:

- The infix operators `+`, `-`, `*`, `&` and `|` aren't defined for Arrays.
  Use `push(x, y)` or `flatten(1)` to concatenate (`[a, b].flatten(1)`),
  `reject { |x| other.include?(x) }` for difference, and the
  `intersection`/`union` methods. `a.&(b)` and `a.|(b)` also work.
- Iterators need a block: `map`, `select` and friends don't return an
  Enumerator without one. Enumerable methods not listed on this page
  (`each_with_index`, `each_slice`, `min`/`max`, `sort_by`, `take`/`drop`,
  `tally`, ...) aren't implemented for Arrays yet.
- A block's parameters aren't destructured from an Array element:
  `[[1, :a]].each { |n, s| }` binds `n` to `[1, :a]` and `s` to `nil`.
- `a[start, length]` and `a[range]` slices aren't supported; use
  `first(n)`, `last(n)` or `split`.
- Splat arguments (`push(*other)`) aren't supported yet.

## Methods

### Access

| Method | Description |
|---|---|
| `[](index)`, `at(index)` | The element at `index` (negative counts from the end), or `nil`. |
| `[]=(index, value)` | Store `value`, padding with `nil` past the end: `a = [1]; a[3] = 4; a # => [1, nil, nil, 4]`. |
| `fetch(index)`, `fetch(index, default)`, `fetch(index) { \|i\| }` | Like `[]`, but an out-of-range index raises `IndexError` unless a default or block is given. |
| `first`, `first(n)` | The first element (`nil` when empty), or the first `n`. |
| `last`, `last(n)` | The last element, or the last `n`. |
| `sample` | A random element. |
| `length`, `size` | The number of elements. |
| `empty?` | Whether there are no elements. |
| `include?(value)` | Whether an element `==` `value`. |
| `index(value)`, `index { \|x\| }`, `find_index(...)` | The position of the first matching element, or `nil`. |
| `count`, `count(value)`, `count { \|x\| }` | The number of elements, of elements `==` `value`, or of those the block accepts. |

### Adding and removing

| Method | Description |
|---|---|
| `push(*values)` | Append values; returns the Array. `<<` appends one. |
| `unshift(*values)` | Prepend values. |
| `pop` | Remove and return the last element (`nil` when empty). |
| `shift` | Remove and return the first element. |
| `clear` | Remove every element. |
| `compact!` | Remove `nil`s in place. |
| `uniq!` | Remove duplicates in place, keeping the first occurrence. |
| `flatten!` | Flatten nested Arrays in place. |

### Transforming

These return a new Array and leave the receiver alone; the `!` forms
change the receiver.

| Method | Description |
|---|---|
| `map { \|x\| }` | The block's result for each element. |
| `select { \|x\| }`, `reject { \|x\| }` | The elements the block accepts (or rejects). |
| `compact` | Without `nil`s. |
| `flatten`, `flatten(depth)` | Nested Arrays spliced in, all the way down or `depth` levels. |
| `uniq` | Without duplicates (by `==`), first occurrences in order. |
| `reverse`, `reverse!` | In reverse order. |
| `rotate(count = 1)`, `rotate!(count = 1)` | Rotated left by `count` (right when negative): `[1, 2, 3].rotate # => [2, 3, 1]`. |
| `sort`, `sort!`, `sort { \|a, b\| }` | Sorted by `<=>`, or by a comparison block returning `-1`/`0`/`1`. |
| `shuffle`, `shuffle!` | In random order. |
| `join(separator = "")` | Elements' `to_s` joined, nested Arrays flattened and `nil` empty: `[1, [2, 3], nil].join(",") # => "1,2,3,"`. |
| `split(value)` | Sub-Arrays between elements equal to `value`: `[1, 2, 3].split(2) # => [[1], [3]]`. |
| `zip(*others)` | Rows of the elements at each index: `[1, 2].zip([3, 4]) # => [[1, 3], [2, 4]]`; short Arrays give `nil`. |
| `transpose` | Rows become columns; every row must have the same length. |
| `product(*others)` | The Cartesian product: `[1, 2].product([3, 4]) # => [[1, 3], [1, 4], [2, 3], [2, 4]]`. |
| `combination(k)` | Every `k`-element combination, as an Array. |
| `permutation` | Every ordering of all the elements, as an Array. |
| `intersection(other)` | The elements also in `other`, without duplicates. Same as `a.&(other)`. |
| `union(other)` | The elements of both, without duplicates. Same as `a.\|(other)`. |
| `pack(format)` | Integer elements packed into a binary String: `C`/`c` (8-bit), `n` (16-bit big endian), `N` (32-bit big endian), `x` (a NUL byte). One directive per element; counts like `C*` aren't supported. |

### Iterating and reducing

| Method | Description |
|---|---|
| `each { \|x\| }` | Yield each element; returns the Array. |
| `find { \|x\| }` | The first element the block accepts, or `nil`. |
| `all?`, `any?`, `none?`, `one?` (with or without a block) | Whether all, any, none, or exactly one element is truthy (or accepted by the block). |
| `inject(initial = nil) { \|acc, x\| }`, `reduce(...)` | Fold the elements with the block, or with a method named by a Symbol: `[1, 2, 3].inject(:+) # => 6`. |
| `sum(initial = 0)`, `sum { \|x\| }` | The sum of the elements (or block results). |
| `group_by { \|x\| }` | A Hash from each block result to the elements that gave it. |

Comparison: `==` and `!=` compare element by element. Every Array also
answers the [Object methods](kernel.md#object) (`dup`, `frozen?`,
`is_a?`, ...).

`Array.new` isn't supported yet; use a literal (`[]`) or a Range
(`(0...3).map { |i| i * i }`).
