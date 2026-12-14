# Data formats: JSON, YAML, CSV, INI and Marshal

All five constants are available directly. The [loader](../../src/vm/loading.zig)
recognizes `require 'json'` and `require 'marshal'`. The names `csv`, `yaml`
and `ini` require an actual file on the load path. Without one they raise
`LoadError` on both engines. Call `CSV.parse`, `YAML.parse` and `INI.parse`
directly as shown below.

## JSON

```ruby
data = JSON.parse('{"name": "Ada", "langs": ["fola", "zig"], "age": null}')
data[:name]                      # => "Ada"   (keys are Symbols by default)
JSON.parse('{"a": 1}', symbolize_names: false)   # => {"a"=>1}
JSON.generate({id: 1, tags: ["x"], ok: true})    # => "{\"id\":1,\"tags\":[\"x\"],\"ok\":true}"
{id: 1}.to_json                  # => "{\"id\":1}"
puts JSON.pretty_generate({a: [1, 2], b: {}})
# {
#   "a": [
#     1,
#     2
#   ],
#   "b": {}
# }
```

| Method | Description |
|---|---|
| `JSON.parse(text, options = {})` | A Hash, Array or scalar. Objects become Hashes whose keys are **Symbols** unless `symbolize_names: false` (unlike Ruby, whose default is Strings). `max_nesting:` limits depth (default 100; `false` or `0` for no limit). `allow_nan: true` accepts `NaN` and `Infinity`. |
| `JSON.generate(value, options = {})`, `value.to_json(options = {})` | Compact JSON. Hash keys become Strings (`to_s` for non-String keys); other objects are written by their own `to_json` if they define one, else as their `to_s` String. `allow_nan:` and `max_nesting:` as for `parse`. |
| `JSON.pretty_generate(value, options = {})` | Indented JSON (two spaces, a space after `:`). |

Errors: `JSON::ParserError` for invalid JSON (with the reason and offset),
`JSON::NestingError` beyond `max_nesting`, and `JSON::GeneratorError` for a
NaN or infinite Float without `allow_nan`, or a String that isn't valid
UTF-8. All three inherit from `JSON::JSONError`.

## YAML

`YAML.parse(text)` reads the subset of YAML that configuration files use:
mappings and sequences nested by indentation, inline `{a: 1}` and `[1, 2]`
collections, and scalars (Strings, quoted or not, Integers, Floats,
`true`/`false`, `null`/`~`). `YAML.generate(value)` writes block style.
Keys are Strings.

```ruby
YAML.parse("a: 1\nb:\n  - x\n  - y\n")   # => {"a"=>1, "b"=>["x", "y"]}
puts YAML.generate({"name" => "fola", "tags" => ["a", "b"]})
```

Anchors and aliases (`&x`, `*x`) and tags aren't supported (they read as
plain text), and the documents of a `---` stream are merged into one.

## CSV

```ruby
CSV.parse("name,city\nAda,\"London, UK\"\n")
# => [["name", "city"], ["Ada", "London, UK"]]
CSV.generate([["name", "city"], ["Ada", "London, UK"]])
# => "name,city\nAda,\"London, UK\"\n"
```

`CSV.parse(text)` returns an Array of rows, each an Array of Strings;
quoted fields may contain commas, `""` for a quote, and line breaks.
`CSV.generate(rows)` writes rows of Strings, Symbols or `nil` (an empty
field), quoting where needed.

## INI

`INI.parse(text)` reads an INI file into a Hash of sections, each a Hash of
String keys and String values. Keys before the first `[section]` go at the
top level; `;` and `#` start comments.

```ruby
INI.parse("[db]\nhost = localhost\nport = 5432\n")
# => {"db"=>{"host"=>"localhost", "port"=>"5432"}}
```

A malformed YAML, CSV or INI document, or a value `generate` can't write,
raises `ArgumentError`.

## Marshal

`Marshal.dump(value)` serializes `nil`, booleans, Integers (big ones too),
Floats, Strings, Symbols, and Arrays and Hashes of them into a binary
String, and `Marshal.load(string)` reads it back. The format is Fola's own
(it starts with `"FOLA\x01"`) and isn't compatible with Ruby's. Objects,
Procs and an Array or Hash that contains itself can't be dumped
(`TypeError`); data `dump` didn't produce raises `ArgumentError`.

```ruby
Marshal.load(Marshal.dump({a: [1, "x", 2.5, nil]}))   # => {:a=>[1, "x", 2.5, nil]}
```
