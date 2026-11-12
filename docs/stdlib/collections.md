# Collections: heaps, priority queues, sorted sets and maps, LRU caches, tries

Six data structures beyond Array and Hash are built in, implemented natively
(`src/vm/collections.zig`). Elements are ordered by `<=>`; comparing
elements that can't be compared (an Integer with a String) raises
`ArgumentError`.

```ruby
h = MinHeap.new([5, 3, 8])
h << 1
h.pop                        # => 1
h.peek                       # => 3

pq = PriorityQueue.new       # :max first by default
pq.push("low", 1)
pq.push("urgent", 10)
pq.pop                       # => "urgent"

s = SortedSet.new([5, 1, 3, 1])
s.to_a                       # => [1, 3, 5]
s.floor(4)                   # => 3
s.between(2, 5)              # => [3, 5]

cache = LRUCache.new(2)
cache[:a] = 1; cache[:b] = 2; cache[:a]; cache[:c] = 3
cache.keys                   # => [:c, :a]   (:b was evicted)

t = Trie.new(["car", "cart", "dog"])
t.with_prefix("car")         # => ["car", "cart"]
t.longest_prefix("cartoon")  # => "cart"
```

## Heap, MinHeap, MaxHeap

A binary heap: `push` and `pop` are O(log n), `peek` O(1). `MinHeap` pops
the smallest element first, `MaxHeap` the largest; `Heap.new { |a, b| }`
orders by a block that answers whether `a` comes out first (or returns
`a <=> b`). `Heap` without a block is a min-heap. Equal elements come out
first in, first out.

| Method | Description |
|---|---|
| `new(items = [])`, `new(items = []) { \|a, b\| }` | A heap holding `items`. |
| `push(*items)`, `<<(item)`, `insert(item)`, `add(item)` | Add elements; return the heap. |
| `pop` | Remove and return the first element, or `nil` when empty. |
| `peek`, `top` | The first element without removing it. |
| `size`, `length`, `count` | The number of elements. |
| `empty?` | Whether there are none. |
| `include?(item)`, `member?(item)` | Whether an element `==` `item`. |
| `to_a` | The elements in pop order, leaving the heap unchanged. |
| `clear` | Remove every element; returns the heap. |
| `to_s`, `inspect` | `#<MinHeap size=6 top=0>`. |

## PriorityQueue

Items with a separate priority. `PriorityQueue.new(:max)` (the default)
pops the highest priority first, `.new(:min)` the lowest; equal priorities
come out first in, first out.

| Method | Description |
|---|---|
| `push(item, priority)` | Add `item`; returns the queue. |
| `pop` | Remove and return the next item, or `nil`. |
| `pop_with_priority` | Remove the next item and return `[item, priority]`. |
| `peek`, `peek_priority` | The next item, or its priority, without removing it. |
| `size`, `length`, `count`, `empty?`, `include?(item)`, `to_a` (items in pop order), `clear`, `to_s`, `inspect` | As for Heap. |

## SortedSet

Unique elements kept in order; lookups are O(log n) by binary search,
inserts and deletes O(n).

| Method | Description |
|---|---|
| `new(items = [])` | A set of `items`. |
| `add(item)`, `<<(item)`, `push(item)` | Add `item` (a no-op if present); return the set. |
| `add?(item)` | Add `item` and return the set, or `nil` if it was present. |
| `delete(item)` | Remove `item`; returns the set. |
| `delete?(item)` | Remove `item` and return the set, or `nil` if it was absent. |
| `include?(item)`, `member?(item)` | Whether `item` is in the set. |
| `first`, `first(n)`, `min` | The smallest element(s). |
| `last`, `last(n)`, `max` | The largest element(s). |
| `shift`, `pop` | Remove and return the smallest, or the largest. |
| `floor(x)` | The largest element `<= x`, or `nil`. |
| `ceil(x)` | The smallest element `>= x`, or `nil`. |
| `between(lo, hi)` | The elements from `lo` to `hi` inclusive, as an Array. |
| `each { \|x\| }` | Yield the elements in order. |
| `to_a`, `entries` | The elements as an Array. |
| `size`, `length`, `count`, `empty?`, `clear` | Size and emptiness. |
| `to_s`, `inspect` | `#<SortedSet: {1, 2.5, 3}>`. |

## SortedMap

A map kept in key order, with the same performance as SortedSet.

| Method | Description |
|---|---|
| `new(hash = {})` | A map holding `hash`'s entries. |
| `[](key)` | The value, or `nil`. |
| `[]=(key, value)`, `store(key, value)` | Set an entry. |
| `fetch(key)`, `fetch(key, default)`, `fetch(key) { \|key\| }` | Like `[]`, raising `KeyError` for a missing key without a default. |
| `delete(key)` | Remove an entry and return its value. |
| `key?(key)`, `has_key?`, `include?`, `member?` | Whether `key` is present. |
| `keys`, `values` | In key order. |
| `first`, `last` | The `[key, value]` pair with the smallest or largest key. |
| `min_key`, `max_key` | The smallest or largest key. |
| `floor(key)`, `ceil(key)` | The `[key, value]` pair with the largest key `<= key` (smallest `>= key`), or `nil`. |
| `between(lo, hi)` | The `[key, value]` pairs with keys from `lo` to `hi`. |
| `each { \|key, value\| }`, `each_pair` | Yield entries in key order. |
| `to_a`, `to_h` | The entries as pairs, or as a Hash. |
| `size`, `length`, `count`, `empty?`, `clear`, `to_s`, `inspect` | As for SortedSet. |

## LRUCache

A fixed-capacity cache that evicts the least recently used entry; every
operation is O(1).

| Method | Description |
|---|---|
| `new(capacity)` | An empty cache holding at most `capacity` entries. |
| `[](key)`, `get(key)` | The value, marking it most recently used; `nil` on a miss. |
| `peek(key)` | The value without changing the order. |
| `key?(key)`, `has_key?`, `include?` | Whether `key` is cached, without changing the order. |
| `[]=(key, value)`, `set(key, value)`, `store(key, value)` | Store an entry as the most recently used, evicting if full. |
| `fetch(key, default)`, `fetch(key) { \|key\| }` | The value, or (without storing it) the default or block value; `KeyError` without either. |
| `getset(key) { \|key\| }` | The value, or the block's value, which is then stored. |
| `delete(key)` | Remove an entry and return its value. |
| `capacity`, `max_size` | The capacity. |
| `capacity=(n)`, `max_size=(n)`, `resize(n)` | Change the capacity, evicting entries that no longer fit. |
| `keys`, `values`, `to_a`, `each { \|key, value\| }` | Most recently used first. |
| `size`, `length`, `count`, `empty?`, `clear` | Size and emptiness. |
| `to_s`, `inspect` | `#<LRUCache capacity=2: {:c=>3, :a=>1}>`. |

## Trie

A prefix tree over String keys, each with a value (`true` by default).
Enumeration is in lexicographic order, and `count_prefix` is O(prefix
length).

| Method | Description |
|---|---|
| `new(words = [])`, `new(hash)` | A trie of `words` (each mapped to `true`) or of `hash`'s entries. |
| `insert(word, value = true)`, `add(...)`, `[]=(word, value)` | Store a word. |
| `<<(word)`, `push(word)` | Store a word with the value `true`; return the trie. |
| `[](word)`, `get(word)` | The word's value, or `nil`. |
| `include?(word)`, `key?`, `member?` | Whether the word is stored. |
| `start_with?(prefix)`, `prefix?(prefix)` | Whether any stored word starts with `prefix`. |
| `with_prefix(prefix)`, `words_with_prefix`, `keys_with_prefix` | The stored words starting with `prefix`, in order. |
| `count_prefix(prefix)` | How many stored words start with `prefix`. |
| `longest_prefix(text)` | The longest stored word that `text` starts with, or `nil`. |
| `delete(word)` | Remove a word, returning its value; empty branches are pruned. |
| `words`, `keys`, `to_a` | Every word, in order. |
| `values`, `to_h`, `each { \|word, value\| }` | Values, a Hash, or each entry, in word order. |
| `size`, `length`, `count`, `empty?`, `clear`, `to_s`, `inspect` | Size and emptiness. |
