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

- Use `+` to concatenate, `-` for difference and `*` with an Integer to
  repeat an Array. For intersection and union use `intersection` and
  `union`. The infix operators `&` and `|` raise `TypeError`.
- A block with two or more parameters spreads an Array element across
  them (`[[1, :a]].each { |n, s| }`), but nested destructuring like
  `|(a, b), i|` isn't supported.
- `to_set` returns a `SortedSet` (there is no unordered `Set`), so the
  elements must be comparable with `<=>`.
- `chunk_while` and `slice_when` return an Array of the chunks rather than
  an Enumerator.
- Slices accept a start and length or a range. For example,
  `[1, 2, 3][1..2]` returns `[2, 3]`.

## Methods

### Access

| Method | Description |
|---|---|
| `[](index)`, `at(index)` | The element at `index` (negative counts from the end), or `nil`. |
| `[]=(index, value)` | Store `value`, padding with `nil` past the end: `a = [1]; a[3] = 4; a # => [1, nil, nil, 4]`. |
| `dig(index, *keys)` | Follow nested Array indices and Hash keys. Returns `nil` on a missing entry. |
| `difference(*arrays)` | A new Array excluding elements found in any argument. |
| `eql?(other)` | Compare lengths, element types and values. |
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
| `insert(index, *values)` | Insert before the index, padding gaps with `nil`. A position of `-1` appends. |
| `replace(other)` | Copy another Array's contents into the receiver and return it. |
| `concat(*arrays)` | Append the contents of each Array and return the receiver. |
| `push(*values)` | Append values and return the Array. `a.push(*other)` expands the elements of `other`. `<<` appends one. |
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
| `map { \|x\| }`, `collect` | The block's result for each element. |
| `select { \|x\| }`, `filter`, `find_all`, `reject { \|x\| }` | The elements the block accepts (or rejects). |
| `filter_map { \|x\| }` | The block's truthy results. |
| `flat_map { \|x\| }`, `collect_concat` | The block's results, with Array results spliced in. |
| `grep(pattern)`, `grep(pattern) { \|x\| }`, `grep_v(pattern)` | The elements `pattern` matches as `case`/`when` would (a Class its instances, a Range what it covers, a Regexp the Strings it matches, otherwise `==`), mapped through the block if given; `grep_v` keeps the rest. |
| `sort_by { \|x\| }` | Sorted by the block's results (stable). |
| `take(n)`, `drop(n)` | The first `n` elements, or all but them. |
| `take_while { \|x\| }`, `drop_while { \|x\| }` | The leading elements the block accepts, or the rest after them. |
| `partition { \|x\| }` | `[accepted, rejected]`. |
| `tally` | A Hash from each element to how often it occurs: `%w[a b a].tally # => {"a"=>2, "b"=>1}`. |
| `chunk_while { \|a, b\| }`, `slice_when { \|a, b\| }` | Runs of consecutive elements, split where the block rejects (or, for `slice_when`, accepts) a neighbouring pair: `[1, 2, 4].chunk_while { \|a, b\| b == a + 1 } # => [[1, 2], [4]]`. |
| `to_a`, `entries` | The Array itself, or a copy. |
| `to_h`, `to_h { \|x\| }` | A Hash from `[key, value]` elements, or from the block's pairs. |
| `to_set` | A `SortedSet` of the elements. |
| `to_s`, `inspect` | The `p` form as a String: `[1, :a].inspect # => "[1, :a]"`. |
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
| `each { \|x\| }`, `each_entry` | Yield each element; returns the Array. |
| `each_with_index { \|x, i\| }` | Yield each element and its index. |
| `each_index { \|i\| }` | Yield each index. |
| `reverse_each { \|x\| }` | Yield the elements last to first. |
| `each_with_object(memo) { \|x, memo\| }` | Yield each element with `memo`; returns `memo`. |
| `each_slice(n) { \|slice\| }`, `each_cons(n) { \|window\| }` | Yield consecutive groups of `n` (the last may be shorter), or every run of `n` neighbours. |
| `cycle { \|x\| }`, `cycle(n) { \|x\| }` | Yield the elements over and over (forever, or `n` times); returns `nil`. |
| `find { \|x\| }`, `detect` | The first element the block accepts, or `nil`. |
| `min`, `max`, `min(n)`, `max(n)` (with an optional `{ \|a, b\| }` comparison block) | The least or greatest element (`nil` when empty), or the `n` least/greatest in order. |
| `minmax` | `[min, max]`. |
| `min_by { \|x\| }`, `max_by { \|x\| }`, `min_by(n) { ... }`, `max_by(n) { ... }` | The element with the least or greatest block result, or the `n` of them. |
| `all?`, `any?`, `none?`, `one?` (with or without a block) | Whether all, any, none, or exactly one element is truthy (or accepted by the block). |
| `inject(initial = nil) { \|acc, x\| }`, `reduce(...)` | Fold the elements with the block, or with a method named by a Symbol: `[1, 2, 3].inject(:+) # => 6`. |
| `sum(initial = 0)`, `sum { \|x\| }` | The sum of the elements (or block results). |
| `group_by { \|x\| }` | A Hash from each block result to the elements that gave it. |

### Enumerators

Called without a block, the iteration methods (`each`, `map`, `select`,
`reject`, `find`, `find_index`, `filter_map`, `flat_map`, `group_by`,
`partition`, `sort_by`, `min_by`, `max_by`, `each_with_index`,
`each_slice`, `each_cons`, `each_with_object`, `each_index`,
`reverse_each`, `cycle`, `take_while`, `drop_while` and their aliases)
return an [Enumerator](kernel.md#enumerator):

```ruby
[1, 2].each_with_index.to_a            # => [[1, 0], [2, 1]]
[1, 2].map.with_index { |x, i| x * i } # => [0, 2]
[1, 2, 3, 4].each_slice(2).map(&:sum)  # => [3, 7]
```

Comparison: `==` and `!=` compare element by element. Every Array also
answers the [Object methods](kernel.md#object) (`dup`, `frozen?`,
`is_a?`, ...).

`Array.new(3, true)` creates `[true, true, true]`.
