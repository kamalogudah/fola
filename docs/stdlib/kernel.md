# Kernel, Object, Range, Regexp and exceptions

## Kernel

Functions available everywhere:

| Function | Description |
|---|---|
| `puts(*objects)`, `print(*objects)` | Write each object's `to_s`; `puts` adds a newline after each (and flattens Arrays). |
| `p(*objects)`, `pp(*objects)` | Write each object's `inspect` on its own line; returns the argument. |
| `warn(*messages)` | Write to standard error. |
| `format(fmt, *args)`, `sprintf(fmt, *args)` | Format with `%s`, `%d`/`%i`, `%f` (with `.N` precision), `%x`/`%X`/`%o`/`%b`, and `%%`, each with an optional `-` or `0` flag and a width: `format("%05.1f\|%-4s\|%x", 3.14159, "ab", 255) # => "003.1\|ab  \|ff"`. `%e`, `%+d` and positional or named directives aren't supported. |
| `rand(max = 0)`, `srand(seed)` | Random numbers: a Float in `[0, 1)`, an Integer in `[0, max)`, or a Float in `[0, max)` for a Float `max`; `srand` seeds the generator. `Random.new(seed).rand(max)` is an independent generator; `Random::Secure` uses the OS's (see [crypto](../crypto.md)). |
| `sleep(seconds = nil)` | Pause; returns the whole seconds slept. |
| `require(name)`, `load(path)` | Load a Fola source file once (`require`), or every time (`load`). Built-in libraries (`json`, `set`, `fola/web`, ...) need no file. |
| `raise(message)`, `raise(Class, message = nil)`, `raise(exception)`, `fail(...)` | Raise an exception (`RuntimeError` for a bare message). |
| `catch(tag) { }`, `throw(tag, value = nil)` | Non-local exit to the matching `catch`, which returns `value`. |
| `exit(status = true)`, `abort(message = nil)` | End the program after running `ensure` blocks; `abort` prints `message` and exits with status 1. |
| `exec(command, *args)` | Replace the process with a program. |
| `trap(signal, command)`, `trap(signal) { }` | As `Signal.trap` (see [processes](process.md)). |
| `binding` | A `Binding` of the current scope. It's live: later changes to the scope's locals show through it, and changes made through it (`eval`, `local_variable_set`) are seen by the scope — even after the method that called `binding` has returned. |
| `eval(code, binding = nil, file = "(eval)", line = 1)` | Parse and run `code` in the calling scope (its locals and `self`), or in `binding`'s. Raises `SyntaxError` if `code` doesn't parse, and `SecurityError` for tainted code under taint checking. `line` is accepted but positions in `code` are reported from line 1. A method named `eval` defined in scope takes precedence. |
| `open(path, mode = "r", perm = nil) { \|file\| }` | As `File.open` (same sandbox and taint checks). An object with a `to_open` method is opened by calling it. A path starting with `\|` is a file name; `open` never runs commands. A method named `open` defined in scope takes precedence. |
| `caller`, `caller_locations` | The call stack, as Strings or location objects (`path`, `lineno`, `label`, `base_label`, `absolute_path`). |
| `breakpoint`, `debugger` | Return a `Binding` of the current scope; under `fola run` this also opens a REPL in that scope (like `binding.irb`). |
| `Rational(n, d)`, `Complex(re, im)`, `URI(text)`, `Pathname(path)` | Conversion functions. |

## Object

Every value answers these:

| Method | Description |
|---|---|
| `class` | Its class. |
| `is_a?(klass)`, `kind_of?(klass)`, `instance_of?(klass)` | Class membership; `instance_of?` ignores superclasses. |
| `respond_to?(name)` | Whether it has a user-defined (or attribute) method `name`. |
| `nil?` | Whether it is `nil`. |
| `equal?(other)` | Identity. |
| `frozen?`, `freeze` | Strings, Symbols and numbers are always frozen. `freeze` marks an object, Array or Hash frozen, but changes to it aren't refused yet. |
| `dup`, `clone` | A shallow copy; `clone` keeps the frozen state and singleton methods. |
| `send(name, *args)`, `__send__`, `public_send` | Call a user-defined method by name. |
| `method(name)` | A `Method` object. |
| `methods`, `singleton_methods` | Method names as Symbols. |
| `singleton_class` | The object's own class. |
| `instance_variables` | Names of set instance variables. |
| `tap { \|x\| }`, `then { \|x\| }`, `yield_self` | Yield the object; `tap` returns it, `then` the block's value. |
| `to_s`, `inspect`, `to_json` | String forms. |

Classes and modules also answer `name`, `superclass`, `ancestors`,
`instance_methods(include_inherited = true)`, `instance_method(name)`,
`method_defined?(name)`, `allocate`, `new`, `include(module)`, and
`attr_reader`/`attr_writer`/`attr_accessor`.

## nil, true and false

| Method | Description |
|---|---|
| `nil.to_s`, `nil.inspect` | `""` and `"nil"`. |
| `nil.to_a`, `nil.to_h`, `nil.to_i`, `nil.to_f` | `[]`, `{}`, `0` and `0.0`. |
| `true.to_s`, `false.inspect` | `"true"`, `"false"`. |
| `&`, `\|`, `^` | Logical and, or and exclusive or with any value's truthiness, called as methods: `true.&(nil) # => false`. |

A `Method` has `call(*args)`, `name`, `owner`, `receiver`, `unbind`, and
`bind(object)` (on an `UnboundMethod`). A `Binding` has `local_variables`,
`local_variable_get(name)`, `local_variable_set(name, value)`,
`local_variable_defined?(name)`, `receiver`, `source_location`,
`eval(code, file = "(eval)", line = 1)`, and `irb` (a REPL in that scope).
`return` in code evaluated through a binding whose method has returned
raises `LocalJumpError`.

## Range

`(1..4)` includes its end, `(1...4)` excludes it. Ranges of Integers are
fully supported; other endpoint types aren't yet (`("a".."c").to_a` raises
`TypeError`), nor are beginless and endless literals. An infinite upper
bound works with `lazy`: `(1..Float::INFINITY).lazy`.

| Method | Description |
|---|---|
| `begin`, `first`, `end`, `last`, `exclude_end?` | Bounds; `first(n)`/`last(n)` and `take(n)` give the first or last `n` elements. |
| `min`, `max`, `size`, `count`, `sum` | Computed without building the elements. |
| `include?(x)`, `member?(x)`, `===`, `cover?(x)` | Whether `x` falls within the bounds (`cover?` accepts Floats). |
| `each { \|i\| }`, `step(n) { \|i\| }` | Iterate, every `n`th element for `step`. Without a block, `each` returns an Enumerator (an `Enumerator::Lazy` for an endless Range). |
| `to_a`, `entries` | The elements. |
| `lazy` | An `Enumerator::Lazy` (below). |
| `to_s`, `inspect` | `1..4`. |

Ranges also answer the [Array](array.md) methods by acting as the Array of
their elements: `(1..4).map { |i| i * i } # => [1, 4, 9, 16]`.

### Enumerator

An iteration method called without a block (`[1, 2].each`,
`(1..4).each_slice(2)`, `{a: 1}.select`) returns an `Enumerator` over what
it would yield.

| Method | Description |
|---|---|
| `each { \|x\| }` | Run the original method with the block: `[1, 2].map.each { \|x\| x * 2 } # => [2, 4]`. |
| `with_index(offset = 0) { \|x, i\| }`, `each_with_index { \|x, i\| }` | Run it with each element's index as a second block argument: `[1, 2].map.with_index { \|x, i\| x * i } # => [0, 2]`. Supported for the each-style methods, `map`, `flat_map`, `filter_map`, `select`, `reject`, `find`, `find_index`, `partition`, `group_by`, `sort_by`, `min_by`, `max_by`, `take_while` and `drop_while`. |
| `with_object(memo) { \|x, memo\| }`, `each_with_object(memo)` | Yield each element with `memo`; returns `memo`. |
| `next`, `peek`, `rewind` | External iteration; `next` past the end raises `StopIteration`. |
| `to_a`, `entries`, `force` | The yielded values: `[1, 2].each_with_index.to_a # => [[1, 0], [2, 1]]`. |
| `first`, `first(n)`, `take(n)` | The first value(s); works on an endless `cycle`. |
| `size` | The number of values (`Float::INFINITY` for an endless `cycle`). |
| `lazy` | An `Enumerator::Lazy` over the values. |
| `to_s`, `inspect` | `#<Enumerator: [1, 2]:each_slice(2)>`. |

Every other [Array](array.md) method answers through the Array of the
yielded values: `[1, 2, 3].each_slice(2).map(&:sum) # => [3, 3]`.

### Enumerator::Lazy

`lazy` defers work until a terminal call: `map`/`collect`, `select`/
`filter`, `reject`, `flat_map`/`collect_concat`, `take(n)`, `drop(n)` and
`zip` chain, and `first(n)`, `to_a`/`force`/`entries` and `each` run the
chain, pulling only the elements needed.

```ruby
(1..Float::INFINITY).lazy.map { |x| x * 2 }.select { |x| x % 3 == 0 }.first(3)
# => [6, 12, 18]
```

## Regexp and MatchData

`/pattern/` or `Regexp.new(text)` is a backtracking regular expression
with Ruby's syntax: literals, `.`, character classes (`[a-z]`, `[^0-9]`,
`\d \w \s` and their negations), anchors (`^ $ \A \z \Z \b \B`),
quantifiers (`* + ? {n,m}`, greedy only), alternation, groups,
named groups (`(?<name>...)`), non-capturing groups, backreferences, and
lookahead and lookbehind. Flags (`/i`, `/m`, `/x`) and lazy quantifiers
(`+?`, `*?`) aren't supported yet.

| Method | Description |
|---|---|
| `match(text)` | A `MatchData`, or `nil`. |
| `match?(text)` | Whether it matches. |
| `=~` | The byte offset of the first match, or `nil`. |
| `source`, `to_s` | The pattern text. |

A `MatchData` has `[](index_or_name)`, `captures` (the groups), `to_a`
(the whole match and the groups), `begin(n)`, `end(n)` (byte offsets), and
`to_s` (the whole match). Strings use Regexps in `match`, `match?`, `=~`
and `gsub` (see [String](string.md)).

## Exceptions

The Ruby hierarchy is built in: `Exception` > `StandardError` >
`ArgumentError`, `TypeError`, `NameError` > `NoMethodError`,
`ZeroDivisionError`, `RuntimeError` > `FrozenError`, `IOError` >
`EOFError`, `KeyError`, `IndexError`, `RangeError`, `SystemCallError` >
`Errno::*`, `SecurityError`, `NotImplementedError`, `LoadError`,
`SyntaxError`, and `StopIteration`. Library errors (`JSON::ParserError`,
`SQLite3::Exception`, `Fola::DB::Error`, ...) are documented with their
libraries.

`begin`/`rescue`/`else`/`ensure`/`retry` work as in Ruby; `raise` with a
class creates an instance, and a class you define must inherit from
`Exception` (normally `StandardError`) to be raised. An exception has
`message`, `class`, `backtrace` and `full_message` (the report printed for
it uncaught); `$!` is the exception being handled. Runtime failures raise
the Ruby exception for them, so `rescue` catches them: `ZeroDivisionError`
for `1 / 0`, `NoMethodError` for a missing method, `ArgumentError` for a
wrong argument count, `TypeError`, `NameError` for an undefined constant,
`LocalJumpError` for `yield` without a block, and `SystemStackError` for
runaway recursion.

## Not yet supported

These Ruby features are missing from the language or the core classes.
Each section of this reference notes its own gaps; the most noticeable
are:

- String interpolation (`"#{x}"`), backticks, `%` formatting on Strings,
  `String#chars`, `#index`, `#count`, `#center`, `#ord`, and character
  (rather than byte) indexing.
- Lambdas and procs (`lambda`, `proc`, `->`), `block_given?`,
  `method_missing`, `define_method`, `Struct`, `Comparable`, and singleton
  methods on arbitrary objects (`def obj.name`).
- `break` and `next` inside blocks, the `rescue` modifier, splat arguments
  (`f(*args)`), `system`, `at_exit`, `gets`, `$stdout`/`STDOUT`.
- The Kernel conversion functions `Integer()`, `Float()`, `String()` and
  `Array()`.
- The Enumerable methods missing from Arrays and Hashes (see [Array](array.md)
  and [Hash](hash.md)), Array and Hash defaults (`Array.new`,
  `Hash.new(0)`), and infix `+`/`-`/`&`/`|` on Arrays.
- `StringIO`, `Set` (use [`SortedSet`](collections.md)), Regexp flags and
  lazy quantifiers, String ranges, `Exception#cause`,
  and enforcement of `freeze`.
