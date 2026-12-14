# String and Symbol

## String

A Fola String is a sequence of bytes, normally UTF-8 (`Encoding::UTF_8`).
Strings are values: operations return new Strings and never change the
receiver, so a String can be shared freely. That is the main difference
from Ruby, and it shows in a few places:

- `[]=`, `<<`, `clear`, `replace` and `tr!` evaluate to their result but
  leave the receiver as it was. Reassign instead: `s = s.tr("l", "L")`,
  `s += "x"` (which rebinds `s`; other references keep the old String).
- Strings report `frozen?` as true.

Other differences:

- `length`, `size`, `[]`, `reverse` and the case methods work on bytes, not
  characters: `"héllo".length # => 6`. ASCII text behaves exactly as in Ruby.
  Case conversion leaves non-ASCII bytes alone (`"héllo".upcase # =>
  "HéLLO"`).
- Interpolation works in double-quoted strings, e.g. `"x = #{42}"`.
- `scan` accepts a String or Regexp. For example, `"aab".scan(/a/)` returns
  `["a", "a"]`.
- `String#%` isn't supported; use `format(fmt, *args)`.

```ruby
s = "hello world"
s.length                 # => 11
s[0]                     # => "h"
s[-5, 5]                 # => "world"
s.split(" ")             # => ["hello", "world"]
s.gsub("o", "0")         # => "hell0 w0rld"
s.gsub(/[aeiou]/) { |m| m.upcase }  # => "hEllO wOrld"
s.capitalize             # => "Hello world"
"a" + "b" * 3            # => "abbb"
format("%05.1f|%-4s|%x", 3.14159, "ab", 255)  # => "003.1|ab  |ff"
```

### Methods

| Method | Description |
|---|---|
| `length`, `size` | The number of bytes. |
| `b` | Returns the receiver without changing the encoding. |
| `getbyte(index)` | Byte value or `nil`. A negative index counts from the end. |
| `ascii_only?` | True if all bytes are below 128. |
| `chr`, `ord` | First UTF-8 character or its integer code point. On empty input `chr` returns an empty String and `ord` raises `ArgumentError`. |
| `codepoints` | An Array of Unicode code points. Invalid UTF-8 raises `ArgumentError`. |
| `index(text, start = 0)`, `rindex(text, offset)` | First or last occurrence of a String in character positions, or `nil`. The optional offset defaults to the end for `rindex`. |
| `rpartition(separator)` | Split at the last occurrence into prefix, separator and suffix. Returns `["", "", self]` if absent. |
| `count(*sets)`, `delete(*sets)` | Count or remove bytes matching every supplied set. Supports ranges and leading `^` for negation. |
| `lines`, `each_line { \|line\| ... }` | Return an Array of lines or yield each line to a required block. Newlines are retained. |
| `chomp`, `chomp(suffix)` | Remove a trailing line ending or a specified suffix. |
| `chop` | Remove the final UTF-8 character, treating CRLF as one ending. |
| `casecmp(other)`, `casecmp?(other)` | Compare ignoring ASCII case. Return an ordering or a Boolean, respectively, and `nil` for a non-String. |
| `swapcase` | Invert ASCII letter case. |
| `center(width)`, `ljust(width)`, `rjust(width)` | Pad to a character width with spaces or an optional second String. Empty padding raises `ArgumentError`. |
| `hex`, `oct` | Parse a leading integer in base 16 or 8. `oct` also recognizes binary and hex prefixes. |
| `bytesize` | The number of bytes. |
| `bytes` | The bytes as an Array of Integers: `"hi".bytes # => [104, 105]`. |
| `empty?` | Whether the String has no bytes. |
| `[](index)`, `[](start, length)` | The one-byte String at `index`, or `length` bytes from `start`; negative positions count from the end; `nil` when out of range. Range slices also work, e.g. `"abc"[1..2]` returns `"bc"`. |
| `[]=(index, value)`, `[]=(start, length, value)` | Evaluates to `value`; the receiver is unchanged (see above). |
| `upcase`, `downcase`, `capitalize` | ASCII case conversion; `capitalize` upcases the first byte and downcases the rest. |
| `strip`, `lstrip`, `rstrip` | Remove leading and/or trailing whitespace. |
| `split(separator = " ", limit = 0)` | Split on a String separator. With the default, split on runs of whitespace and drop leading whitespace. A positive `limit` caps the number of fields; trailing empty fields are dropped unless `limit` is negative. |
| `include?(text)` | Whether `text` occurs in the String. |
| `start_with?(*prefixes)`, `end_with?(*suffixes)` | Whether the String starts (ends) with any of the arguments. |
| `sub(pattern, replacement)`, `sub(pattern) { \|match\| }` | Replace the first occurrence of the String `pattern`. |
| `gsub(pattern, replacement)`, `gsub(pattern) { \|match\| }` | Replace every occurrence of a String or Regexp `pattern`, with a String or with the block's result. An empty pattern matches between every byte. |
| `scan(text)` | Matches of a String or Regexp as an Array. |
| `match(pattern)` | A `MatchData` for the first match of a Regexp or String, or `nil`. `match[0]` is the whole match, `match[1]` the first group. |
| `match?(pattern)` | Whether the Regexp or String matches. |
| `=~` | The byte offset of the first match of a Regexp or String, or `nil`. |
| `tr(from, to)`, `tr!(from, to)` | Map each byte in `from` to the byte at the same position in `to`; both accept ranges (`"a-y"`, `"b-z"`), and `to` is padded with its last byte. |
| `squeeze(chars = nil)` | Collapse runs of the same byte to one. With `chars` (ranges allowed), only those bytes; without, only whitespace. |
| `reverse` | The bytes in reverse order. |
| `clear`, `replace(other)` | Evaluate to `""` and `other`; the receiver is unchanged. |
| `to_i` | The leading integer, `0` if none. Leading whitespace is skipped, and a `0x` prefix reads hex (`"0x1A".to_i # => 26`, unlike Ruby). |
| `to_f` | The leading decimal or scientific number, `0.0` if none. |
| `to_s` | The String itself. |
| `inspect` | The String in double quotes. Control characters aren't escaped yet (`"a\nb".inspect` contains a real newline). |
| `intern`, `to_sym` | The Symbol with this name. |
| `<=>` | Byte-wise comparison: `-1`, `0` or `1`. |

Operators: `+` (concatenation), `*` (repetition), `==`, `!=`, `<`, `<=`,
`>`, `>=`, and `<<` (which evaluates to the longer String without changing
the receiver).
Every object also answers the [Object methods](kernel.md#object) such as
`frozen?`, `dup`, `is_a?` and `respond_to?`.

## Symbol

A Symbol is an immutable name, written `:name` (or `:"with spaces"`).
Equal Symbols are the same object, which makes them cheap Hash keys.

| Method | Description |
|---|---|
| `to_s`, `to_str`, `name`, `id2name` | The name as a String. |
| `to_sym`, `intern` | The Symbol itself. |
| `inspect` | The name with its colon: `:a.inspect # => ":a"`. |
| `length`, `size` | The number of characters in the name. |
| `<=>` | Compares names, `nil` against a non-Symbol. |

Symbols compare with `==`, and `&:name` turns a Symbol into a block that
calls that method: `[1, 2, 3].select(&:odd?) # => [1, 3]`.
