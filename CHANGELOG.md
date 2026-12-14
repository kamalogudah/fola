# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed
- `fola --version` now reports the package and Prism versions. Use
  `fola --help` for commands, engine selection and profiling behavior.
- `folac --help` and `fola build --help` describe how scripts are bundled
  with the target interpreter.

### Added
- Release workflow builds and attaches Linux, macOS (arm64, x86_64) and
  experimental Windows archives with SHA-256 checksums to each GitHub release;
  `scripts/install.ps1` installs the Windows archive.

## [0.0.3] - 2026-11-24

### Added
- `Comparable` (`==`, `<`, `<=`, `>`, `>=`, `between?`, `clamp` through the
  including class's `<=>`) and a minimal `ARGF` (`filename`, `path`, `argv`,
  `to_s`) in the tree walker.
- Rescue modifier (`expr rescue fallback`, rescuing `StandardError`) and
  `alias new old` / `alias_method :new, :old` for user-defined methods
  (`NameError` when the original isn't one).
- Constant path assignment (`Mod::NAME = value`, `::NAME = value`) and its
  `||=` / `&&=` / `op=` forms. Anonymous classes assigned this way are named
  `Mod::NAME`. Assigning into a non-class/module raises `TypeError`.
- Beginless and endless range literals (`(..5)`, `(...5)`, `(1..)`, `(1...)`)
  and `Range.new(nil, n)`: `begin`/`end` return `nil` for the open side, and
  they work in `case`/`when`, `include?` and slicing (`arr[1..]`, `arr[..2]`),
  in both the VM and the tree walker. Iterating a beginless range raises.
- `class << self` / `class << obj` (singleton class bodies): `def`s and
  `attr_*` in the body become singleton methods, in both the VM and the tree
  walker.
- `def obj.name` for any receiver (a local, constant or expression): a class
  or module gets a class method, an object a per-object singleton method, in
  both the VM and the tree walker.
- `__FILE__` (the script path, also inside `require_relative`d files) and
  `__LINE__` (the source line) in both the VM and the tree walker.
- Tree walker: an object's `method_missing` receives calls no method answers;
  an implicit Integer argument (`Array#at`, `MatchData#end`) converts through
  `to_int`; `File.basename`/`dirname`/`extname`/`split` convert through
  `to_path`; `String#scan` takes a Regexp (captures give an Array per match);
  `Array[1, 2]` (also on a subclass); `protected`/`public` in a class body;
  `public_instance_methods`; interpolated Regexp literals (`/a#{x}b/`);
  `Bignum#lcm`; `FrozenError` from a mutating method on a frozen Array.
- Regexp: POSIX bracket classes (`[[:alpha:]]`, `[[:^digit:]]`) and Unicode
  property escapes (`\p{Alpha}`, `\P{L}`, `\p{^Digit}`, ASCII-only for the
  named ones; scripts like `\p{Han}` match multibyte bytes); `Regexp.new`
  raises `RegexpError` for an unterminated `\p{`.
- ruby/spec shim: `should_not_receive`, `mock_to_path`, `TOLERANCE` (issue #248).
- ruby/spec shim: real `ruby_version_is`, `ruby_bug`, `platform_is` and
  `platform_is_not` guards. fola reports Ruby 3.4.0 on `x86_64-linux`, so
  blocks for newer versions, Windows/macOS or 32-bit platforms are skipped
  instead of run (issue #245). A Range of Strings (`""..."4.0"`) now
  evaluates on the tree walker, as a bounds-only Range (`begin`, `end`,
  `exclude_end?`).
- ruby/spec shim: `Integer()`/`Kernel.Integer` (prefixes, bases, underscores,
  `exception: false`), the `be_computed_by` matcher, and `before(:all)` /
  `after(:all)` (state shared across a group's examples).
- `Array#+`, `#-`, `#*` (repeat or join) and `#concat`; `Array#[]` with a
  range or `(start, length)`; `String#[]` with a range or a substring, on both
  engines (issue #241).
- `Class.new(superclass = Object) { ... }` builds an anonymous class whose
  block runs with the class as `self`; a constant assignment (`K = Class.new`)
  names it. `Class#to_s`/`#inspect` print the name, or `#<Class:0x...>` while
  anonymous, and `name` is `nil` then. `defined?(expr)` reports
  `"local-variable"`, `"method"`, `"constant"`, `"expression"`,
  `"assignment"`, `"yield"`, `"super"` and the like, or `nil`, without running
  the expression (tree walker; the VM falls back to it). `Proc#lambda?`.
  `respond_to?` consults a user-defined `respond_to_missing?`. Integer
  literals up to 64 bits (`9223372036854775807`) parse (issue #240).
- Reopening built-in classes: methods defined in `class Object`, `module
  Kernel`, `class Array`, `class Integer` (and `Float`, `String`, `Symbol`,
  `Hash`, `NilClass`, `Numeric`, `Range`, `Proc`) are now visible on built-in
  values, on both the bytecode VM and the tree walker (issue #239). `send` and
  `respond_to?` see them too, and `Kernel` is mixed into `Object`. On the
  tree walker `class Array` used to define a second class of that name. A
  method the built-in class already has is not replaced yet.
- Splat in call arguments: `foo(*args)`, `foo(a, *rest, b)` and `foo(**opts)`
  (also mixed with plain keywords, `foo(a: 1, **opts)`) on both the bytecode VM
  and the tree walker (issue #238). A `**opts` in a Hash literal merges too.
- `Range` is a top-level constant on the tree walker, so `Range`,
  `x.is_a?(Range)` and `class R < Range` resolve (ruby/spec fixtures failed to
  load without it), and `Range.new(first, last, exclude_end = false)` builds
  an Integer Range like a `..`/`...` literal.
- ruby/spec support: `vendor/ruby-spec` and `vendor/mspec` are submodules
  (`git submodule update --init`), `fola spec --mspec FILE|DIRECTORY` runs
  ruby/spec files against a small MSpec shim (`src/mspec/shim.rb`), and
  `scripts/rubyspec.py` runs a whole tree and reports how many files load and
  how many examples pass, with the most common causes of failure. See
  `docs/ruby-spec.md`.
- `&expr` block arguments other than a Symbol (`each(&block)`,
  `instance_eval(&block)`) on the tree walker; the bytecode VM leaves such
  calls to the tree walker.
- `instance_eval { ... }` and `instance_exec(*args) { ... }` with a block run
  it with `self` set to the receiver (tree walker).
- `lambda { }`, `proc { }` and the `->(x) { }` literal create a Proc (tree
  walker).
- `require_relative` on the tree walker.

### Fixed
- ruby/spec timeouts (issue #247): `queue << item` on the tree walker (it
  failed outside a thread and hung inside one), `Array.new(size)`,
  `Array.new(size, value)`, `Array.new(size) { |i| ... }` and `Array.new(array)`
  (they returned an empty object), `ConditionVariable` waiters wake first-in
  first-out, no longer take a signal meant for another thread (two threads
  passing control back and forth deadlocked), and end on `Thread#run` /
  `Thread#wakeup` (both engines), `File.join` with a recursive array raises
  `ArgumentError` instead of overflowing the stack, `Array#product` raises
  `RangeError` for an unreasonably large result, and a regexp match over a
  long string (`ENV.inspect =~ /.*/`) no longer overflows the native stack.
- Interpreter crashes found by ruby/spec (issue #246): bigint `/` and `%`
  (they asserted on a zero divisor and returned the wrong operand), `Array#sort`
  with an inconsistent block, `Hash#each` and the other Hash iterators when
  the block mutates the hash, `Array#each` and friends when the block grows
  the array, `String#tr` with a reversed range, a Thread body reading dead
  call frames (`Mutex#synchronize` raising in a thread), and `IO#dup` sharing
  one file descriptor between two objects.
- `throw` without a matching `catch` raises `UncaughtThrowError` (also across
  a Thread), `catch` without a tag and `catch { |tag| }` work, `return` and
  `break` in a lambda return from the lambda, `Array#combination` with a
  negative size is empty, and `Array#transpose` raises `IndexError` or
  `TypeError` instead of failing with an out-of-memory error.
- A `&block` parameter kept a pointer to the caller's stack for the block;
  storing the block (`@blocks << block`) and calling it later read freed
  memory. The block, and the scope it closes over, are now kept alive.
- Dividing by a zero Float (`1.0 / 0`, `0.0 / 0.0`, `1 / 0.0`) gives
  Infinity or NaN as in Ruby instead of raising `ZeroDivisionError`; only
  Integer division by zero raises.

## [0.0.2] - 2026-11-15

### Fixed
- On the bytecode VM, `Time + 60`, `Time - Time`, comparisons of Times, and
  the operators of `Date`, `Pathname` and URI objects raised `TypeError`;
  they now go through the tree walker's operators, as `fola run` did before
  it used the VM (#214). `tests/parity/time_operators.fola` covers it.

### Changed
- Bytecode constant-pool indices are now 32-bit (#232), so a program with
  more than 65,536 constants no longer fails with `TooManyConstants`. Every
  operand that names a pool slot (`push_const`, `call_method`,
  `call_method_block`, `define_class`, `define_module`, `define_method`,
  `exec_class_body`, `push_constant`, `set_constant`,
  `push_scoped_constant`, `push_class_var`, `set_class_var`, `get_ivar`,
  `set_ivar`, `push_global`, `set_global`, `scope_hint` and the class of
  `push_handler`) takes 2 more bytes (`OperandKind.pool`); local and upvalue
  slots stay 16-bit. `CATCH_ALL_CLASS`, `BREAK_CLASS` and `RETURN_CLASS` are
  now the last three `u32` values, and `ConstantPool.max_constants` stops
  short of them.
- `docs/architecture.md` and the README now say that `fola run` runs on the
  bytecode VM by default, falling back to the tree walker (#214).
- Faster bytecode VM (#228): `add`, `sub`, `mul`, `<`, `>`, `<=` and `>=`
  on two Integers run in place without calling the general operators
  (about 20% faster on the `loop`, `fib` and `objects` benchmarks). The
  compiler folds Integer-literal arithmetic (`60 * 60`) and no longer
  emits code after a `return`.

### Added
- `return` in a block on the bytecode VM (#214) returns from the method the
  block was written in, through `yield`, built-ins and `ensure`. A method
  with such a block registers a `RETURN_CLASS` handler when it starts, and
  the new `return_method` opcode unwinds to it.
- `zig build test-parity` (also part of `zig build test`, and run in CI)
  runs each program in `tests/parity` on the tree walker and on the
  bytecode VM (`tests/engine_parity.py`) and fails if their output, exit
  status or first error line differ (#214).
- `break` in a block on the bytecode VM (#214): it ends the call the block
  was given to with its value, through `yield`, built-ins, `ensure` and
  nested blocks. New `break_block` and `break_value` opcodes; the call
  registers a `BREAK_CLASS` handler, and the break unwinds to it as an
  exception does. `loop do ... end` now works on both engines (it is
  `while true`).
- String interpolation (`"a#{x}b"`, `"a#@x"`, adjacent literals) on both
  engines (#214): the translator turns it into `"a" + (x).to_s + "b"`, so
  each value goes through its own `to_s`.
- `fola run` now runs on the bytecode VM by default (#214), falling back to
  the tree walker for a program the compiler can't handle yet (`redo`,
  `when *list`), for `--profile`, and for a program that uses FolaSpec. `--vm` runs on the VM only and reports
  such a program as an error, `--tree-walker` forces the evaluator, and
  `FOLA_ENGINE` (`vm`, `auto`, `tree_walker`) sets the default. The sandbox
  options (`--sandbox`, `--sandbox-root`, `--allow-net`, `--safe`) and
  `$SAFE` work on the VM. On `fola run` its calls are about 2x faster than
  the tree walker's (the larger ratios in `docs/benchmarks.md` are against
  the tree walker on a slower allocator). The REPL still uses the tree
  walker.
- The VM runs the tree-walker's built-in methods (`vm_bridge.zig`): the
  methods of Array, Hash, String, Range and Object (`class`, `inspect`,
  `is_a?`, ...), `Math`, `Time`, `File`, `Process` and other built-in
  classes (`Regexp.new`, `Set.new`, ...), the `Kernel` functions `format`,
  `rand`, `warn`, `exit`, `trap`, ..., and `ENV`, `ARGV` and `DATA`. The
  tree-walker is given the receiver, the arguments and the block, and runs
  the blocks and methods it calls back on the VM, so an exception raised
  inside a block passes through unchanged. The VM and the tree-walker share
  one class per built-in name.
- `at_exit` on the VM runs its blocks, last registered first, when the
  program ends, after an uncaught exception (which is reported after
  them), and before `exit` and `abort`; the tree walker has no `at_exit`
  yet.
- The bytecode VM supports `attr_reader`, `attr_writer` and `attr_accessor`
  (#214), and `JSON` (`parse`, `generate`, `pretty_generate`, `#to_json`,
  the `JSON::*Error` classes), with the tree walker's output. A user
  `to_json` or `to_s` on an object is called while generating, through a
  new `VM.callMethodNamed`; a method called from a built-in now returns to
  it (`return_op` honors the nested loop's stop depth).
- `zig build bench` gains method-call, block and string/array benchmarks.
- The bytecode compiler compiles classes and objects (#209): `class Foo`
  and `class Foo < Bar`, `module` with `include`, instance methods and
  `def self.` class methods, ivar reads and writes, `self`, constant reads,
  `Foo.new(...)` running `initialize`, and `receiver.method(args)` calls.
  Classes are created at run time by new `define_class`, `define_module`,
  `exec_class_body`, `define_method` and `push_constant` opcodes, so
  reopening a class adds to it, and redefining a method clears the VM's
  inline caches. `zig build bench` gains a recursive method-call benchmark.
- The bytecode compiler and VM support global variables (#210): `$x`,
  `$x = ...` and compound assignment such as `$count += 1` compile to the
  `push_global`/`set_global` opcodes, which the VM now executes. `$0` and
  `$PROGRAM_NAME` read the VM's new `program_name` field (`nil` when unset).
- Compound assignment to a global (`$x += 1`, `$x -= 1`, ...) works on the
  tree-walker too; it was previously rejected by the translator.
- The bytecode compiler compiles blocks, `yield`, `raise` and exception
  handling (#211). Blocks (`do ... end` / `{ ... }` with positional
  params) can be passed to any user method, and read and assign the locals
  around them. `yield` runs a block with the `self` of the code that wrote
  it, a `yield` inside a block reaches the enclosing method's block, and
  `block_given?` works. `raise` (with a message, a class, a class and
  message, an exception object, or nothing to re-raise),
  `begin`/`rescue` (class matching including subclasses, several classes
  per clause, `=> e`, bare `rescue` for `StandardError`), `else`, `ensure`
  and `retry` behave as on the tree-walker, as does `def` with `rescue`.
  The VM gains the `call_method_block`, `push_upvalue`/`set_upvalue`,
  `block_given`, `match_exception` and `build_exception` opcodes, the core
  exception classes (`StandardError`, `RuntimeError`, `ArgumentError`, ...),
  `Exception#message`, and `SomeError.new("message")`.
- `block_given?` works on the tree-walker (it was an unknown method).
- The bytecode compiler compiles `def` with every parameter kind (#212):
  optional parameters (whose defaults can use earlier parameters), `*rest`
  and required parameters after it, required and optional keywords,
  `**opts`, and `&blk`, which can be run with `blk.call(...)`. Keyword
  arguments, and array and hash literals in general, compile to the new
  `build_hash`/`build_array` opcodes. `return` works anywhere in a method
  body outside a block, running the `ensure` code of every `begin` it
  leaves. `def self.foo` at the top level defines a top-level method. The VM
  binds arguments in the new `src/vm/args.zig`, reports `MissingKeyword`
  and `UnknownKeyword`, and gains the `jump_if_arg_given` opcode for
  defaults.
- The bytecode compiler and VM support ranges, indexing and splats (#215):
  `a..b` and `a...b` build a Range (new `build_range` opcode) answering
  `begin`, `end`, `exclude_end?`, `size`, `to_a`, `include?` and `to_s`;
  `x[i]` and `x[i] = v` read and write Arrays, Hashes and Strings, and
  still call a class's own `[]`/`[]=`; and `[*a, b]` spreads Arrays, Hashes,
  Ranges and `nil` into an array literal (new `append_splat` opcode). The
  VM's `puts`/`print` show arrays, hashes and ranges as the tree-walker does
  (`[1, "a"]`, `{:a=>1}`, `1..3`), and an array or hash that contains itself
  prints as `[...]`/`{...}`.
- Splats in array literals (`[*a, b]`) work on the tree-walker too; the
  translator used to reject them.
- The VM calls built-in methods from a standard library it shares with the
  tree-walker (#216, first part). `src/vm/builtins.zig` defines the
  interface: each built-in takes its receiver and arguments as values plus
  an engine context that runs blocks, so it is written once and compiled
  for both engines. Integer, Float and Symbol methods (`5.times { }`,
  `1.upto(3) { }`, `255.to_s(16)`, `3.7.round`, `:a.to_s`, ...), the
  methods of `nil`, `true` and `false`, and `puts`/`print`/`p`/`pp` now
  work on the VM with the same output as the tree-walker. The VM runs a
  built-in's block in a nested dispatch loop, so blocks can call methods,
  `yield`, nest, and raise exceptions that are rescued outside the
  built-in. Each call site caches the built-in it found. `zig build
  test-vm` runs the VM's tests.
- `Integer#between?`, `#clamp` and `#inspect`, the same on Float,
  `Symbol#inspect`, `#length`, `#size`, `#name`, `#id2name` and `#<=>`, and
  `nil.to_s`, `nil.inspect`, `nil.to_a`, `nil.to_h`, `nil.to_i`, `nil.to_f`,
  `true.to_s`/`false.to_s` and `&`, `|`, `^` on `nil`, `true` and `false`.
- `respond_to?` knows the built-in methods of Integers, Floats, Symbols,
  `nil`, `true` and `false`.
- Constants and class variables (#217, #231), on both the tree-walker and the
  bytecode VM. `MAX = 10` defines a constant in the enclosing class or
  module body, or at the top level; `class`/`module` statements nested in
  a module define their constant there, so `Outer::Inner` and
  `Outer::LIMIT` work. Constants outlive the class body that defined
  them: a method sees its class's nested classes, `A::B.new` resolves by
  path, and reopening `A` then `B` adds to the existing `A::B`. A bare constant is found as in Ruby: through the
  enclosing class bodies, then the current class's superclasses and
  included modules, then the top level (`::MAX`). `@@count`, `@@count =`
  and `@@count += 1` share a class variable between a class, its instances
  and its subclasses; reading one that isn't set raises `NameError`, and
  using one at the top level raises `RuntimeError`. The VM gains the
  `set_constant`, `push_scoped_constant`, `push_class_var` and
  `set_class_var` opcodes, and knows the core classes and modules as
  constants (`Object`, `Integer`, `Float`, `String`, `Array`, `Hash`,
  `Math` with `Math::PI` and `Math::E`, `Float::INFINITY`, and the
  exception classes).
- `Math` is a module constant on the tree-walker (it was only usable as a
  method receiver).
- The remaining control flow (#218), on both the tree-walker and the
  bytecode VM: `break`, `next` and `redo` in `while`/`until` loops (with a
  value, from inside an expression, and through `ensure`), `next` in a
  block, `begin ... end while` (the body runs once first), `for x in ...`
  and `for k, v in hash` loops, `case`/`when` (several conditions, `when`
  without a subject, `else`), multiple assignment and destructuring
  (`a, b = b, a`, `first, *rest = list`, nested `(b, c)`, into locals,
  ivars, globals, class variables, `obj.attr` and `list[i]`), `||=` and
  `&&=` on locals, ivars, globals, indexes and attributes, and `op=` on
  indexes and attributes (`counts[key] += 1`, `obj.total += n`, with the
  receiver and index evaluated once). `return a, b` returns `[a, b]`.
  The bytecode compiler also compiles `&&`/`||`/`and`/`or` (short-circuit)
  and `~`. The VM gains the `bit_not`, `mark_stack`, `reset_stack` and
  `destructure` opcodes, `===` for classes and modules (matching their
  instances) and plain values, and `size`/`length`/`to_a` on Arrays and
  Hashes. Not yet on the VM: `break` and `redo` in a block, and
  `when *list`.
- `pattern === value` works on the tree-walker for classes, Regexps and
  plain values (it was an unknown method except on Ranges), and calls a
  user-defined `===`. `break` in a block ends the method call the block
  was passed to.
- `case`/`in` pattern matching on the bytecode VM (#219), matching the
  tree-walker: value patterns (literals, ranges, classes, constants),
  array, find (`[*, x, *]`) and hash patterns with `*rest`, `**rest` and
  `**nil`, `Const(...)`/`Const[...]`, bindings, captures (`Integer => n`),
  pins (`^x`, `^@x`, `^(expr)`), alternatives (`|`), `if` and `unless`
  guards, `deconstruct`/`deconstruct_keys` on your own classes, and the
  one-line `value in pattern` (true or false) and `value => pattern`.
  When nothing matches and there's no `else`, `NoMatchingPatternError`
  is raised. The VM gains the `deconstruct`, `deconstruct_keys`,
  `match_length`, `match_key`, `hash_except` and `slice_array` opcodes.
- `super` on the bytecode VM (#220): `super(args)`, `super()`, and bare
  `super`, which passes on the method's arguments (the current values of
  its parameters, with `*rest` spread out and keywords passed as
  keywords). Lookup continues after the class or module that defined the
  running method, through included modules and the superclass chain, and
  `super` in a class method calls the superclass's class method. `super`
  passes on the method's block unless it has a block of its own, and
  works inside a block in the method. The VM gains the `invoke_super`
  opcode.
- On the tree-walker too: pins, captures, `unless` guards, `Const(...)`
  patterns, `deconstruct`/`deconstruct_keys`, `**rest`/`**nil`, and
  `value in pattern` / `value => pattern` (all previously rejected).
- Runtime failures are Ruby exceptions that `rescue` catches, on both
  engines (#221): dividing by zero raises `ZeroDivisionError` ("divided by
  0"), a missing method `NoMethodError` ("undefined method 'foo' for nil",
  "... for an instance of Foo", "... for class Foo", "... for main"), a
  wrong argument count `ArgumentError` ("wrong number of arguments (given
  2, expected 1)"), an operand of the wrong type `TypeError`, an undefined
  constant `NameError` ("uninitialized constant Foo"), `yield` without a
  block `LocalJumpError`, and `super` with no method above it
  `NoMethodError` ("super: no superclass method 'go' ..."). The two engines
  share the class and message for each (`src/vm/exceptions.zig`).
- Runaway recursion raises `SystemStackError` ("stack level too deep") on
  both engines instead of crashing: the VM allows 10,000 nested calls, and
  both stop before the native stack runs out.
- `Exception#full_message` returns the report `fola run` prints for an
  uncaught exception, on both engines.
- The bytecode compiler records which source line each instruction came
  from (#222), in a compact line table on the `Chunk` (one entry per run of
  instructions on the same line, looked up with `Chunk.lineAt`), along with
  the chunk's file name (`Chunk.file`). The disassembler shows each
  instruction's line.
- On the VM, a raised exception has a backtrace, `caller` and
  `caller_locations` (with `Thread::Backtrace::Location`'s `path`,
  `lineno`, `label` and `to_s`) list the enclosing call sites, and an
  uncaught exception's report lists them, all as on the tree-walker:
  `script.rb:3:in `fetch'`. A runtime failure such as `1 / 0` also gets a
  backtrace on the VM, starting at the failing operator (`in `/'`). An
  exception's backtrace is set the first time it's raised, so re-raising
  it keeps where it came from, and one that was never raised has none.
- `VM.writeUncaught` reports an exception the VM didn't rescue the way
  `fola run` reports one for the tree-walker. `call_method`'s argc operand
  carries an `IMPLICIT_SELF` flag for receiver-less calls, so a call has at
  most 127 arguments.
- The bytecode VM has a top-level `main` object and loads other files
  (#225). The top-level `self` is `main` (`puts self` prints `main`), and a
  top-level `def` is a private method of `Object`: classes and their
  instances, class bodies and values such as `5` all reach it by an
  ordinary lookup, while `5.helper` or `widget.helper` raises
  `NoMethodError` ("private method 'helper' called for ...") and
  `self.helper` works. A `def` redefined later (or by a required file)
  takes over at every call. A class without a superclass now inherits from
  `Object`.
- `require`, `require_relative` and `load` run on the VM (set
  `VM.parser`, e.g. to `loader.parseSource`, and `VM.lib_paths` for `-I`,
  `$FOLALIB` and folagem package directories). They follow the
  tree-walker's rules, now shared in `vm/loading.zig`: `require` searches
  `$LOAD_PATH` (or takes an absolute, `./`, `../` or `~` path), trying
  `.fola` then `.rb`; builtin libraries such as `json` are only recorded;
  each file loads once, by its real path, recorded in `$LOADED_FEATURES`
  before it runs (so cycles end) and dropped again if it raises; `load`
  runs the file each time. `require_relative` looks next to the file the
  call is in. A missing file raises `LoadError`, a file that doesn't parse
  `SyntaxError`. A loaded file runs at the top level with locals of its
  own, and is compiled onto the end of the VM's chunk (`Compiler.compileOnto`)
  so inline caches and offsets stay valid. Backtraces name each frame's own
  file (`Chunk.files`/`Chunk.fileAt`). `VM.init` now takes a mutable
  `*Chunk`, which must be allocated from the VM's allocator.
- `Thread`, `Mutex`, `Queue`, `SizedQueue`, `ConditionVariable`, `Fiber`
  and `Ractor` run on the bytecode VM (#226), with the tree-walker's
  methods and error messages, along with `Kernel#sleep` and `Thread::Mutex`.
  Each Ruby thread runs on its own OS thread, and the threads take turns
  holding an interpreter lock (the scheduler in `vm/thread.zig`, shared
  with the tree-walker), so a built-in such as `Integer#times` can be
  switched away from in the middle of its block, which is what lets a
  `Fiber` yield from one. What each thread has of its own (instruction
  pointer, operand stack, call frames, exception handlers) is a
  `ThreadState`, saved and restored whenever the lock changes hands; the
  constants, globals, classes and heap stay shared. A busy thread is
  preempted every few thousand instructions, `Thread#kill` takes effect at
  the next instruction (without running `ensure` clauses), and threads
  still running when the main program ends are stopped. A block given to
  `Thread.new`, `Fiber.new` or `Ractor.new` reads and writes the locals
  around it (also in a method or block that has returned by the time the
  thread runs them: they move to the heap when their frame returns). A
  `Ractor` is a thread with no global variables, no class definitions, no
  access to the locals around its block, and copies for messages, as on the
  tree-walker; it shares the VM's heap and classes rather than having a VM
  of its own. The collector scans the stack and `ThreadState` of every
  waiting thread (`gc_heap.ForeignStack`), so the VM, unlike the
  tree-walker, keeps collecting once a program has started a thread.
  `zig build test-thread` now runs the concurrency tests on the VM as well,
  and the VM's GC stress run covers them.
- The bytecode VM runs sessions and evaluates code at run time (part of
  #227). `VM.startSession`/`VM.runInput` run one input after another in a
  single top-level frame, so the locals, methods, classes and constants an
  input defines are there for the next (the basis of a VM REPL); an
  uncaught exception or a syntax error ends only its input. `eval(string)`,
  `local_variables` and `instance_eval`/`class_eval`/`module_eval` of a
  string compile the code at run time as a block written where the call is,
  so it reads and writes the caller's locals (a new `scope_hint` opcode
  tells each such call which variables are in scope); a method of the same
  name defined by the program wins. Parsing takes the scope's locals
  (`loader.parseWithLocals`), so a bare `x` is a variable read. Still
  missing: `binding`/`Binding#eval`, the REPL front end, and the profiler,
  sandbox, native/WASM and FFI-callback work the issue lists.

### Changed
- The bytecode compiler no longer resolves a bare call to an earlier
  top-level `def` at compile time (`push_const` + `call`); every such call
  is a `call_method` with an inline cache, so a method redefined by a later
  `def` or a required file is the one that runs.
- Bytecode jump and exception-handler targets are now 32-bit absolute
  offsets (#224), so a program no longer fails with `JumpTooFar` once it
  compiles to more than 64 KB of bytecode. `jump`, `jump_if_false`,
  `jump_if_true`, `jump_if_arg_given` and `push_handler` each take 2 more
  operand bytes; the disassembler prints them as before. (Constant-pool
  indices were widened too in #232.)
- An uncaught exception's report names its class, as in Ruby:
  `script.rb: bad input (ArgumentError)`. A runtime failure nobody rescued
  (such as `1 / 0`) is reported the same way and exits with status 1,
  rather than printing a Zig error trace.
- `case`/`in` value patterns test with `===`, as in Ruby, so `in Integer`,
  `in 1..5` and a class's own `===` work (they were compared with `==`).
  A pattern's variables are assigned as it matches, as in Ruby, so a
  clause that fails part-way (or whose guard fails) may leave some of them
  assigned, and `in {}` matches only an empty Hash (it matched any Hash).
  `NoMatchingPatternError` is a `StandardError`, so `rescue => e` catches
  it.

### Fixed
- The bytecode VM garbage-collects every value it creates, not just
  objects (#223). It now allocates from the conservative heap the
  tree-walker uses (`gc_heap.zig`), which replaces the VM's own collector
  (`gc.zig`). Strings, arrays, hashes, ranges, classes and big integers that
  are no longer reachable are freed, so a long-running loop no longer
  leaks. Values stored in object fields, globals and constants stay alive.
  Runtime strings are still interned, but the table no longer keeps them
  alive. `VM.init` now returns an error union.
  `zig build test-vm-gc-stress` runs every VM test with a collection on
  every allocation, and `zig build bench` gains a memory benchmark for an
  allocating loop.
- On the tree-walker, `p` and `puts` print an array or hash that contains
  itself as `[...]` or `{...}`, as the VM already did, instead of
  overflowing the stack. The VM's `puts` prints a big Integer's digits
  instead of `#<Integer>`.
- The VM's garbage collector no longer recurses forever on an array or hash
  that contains itself (`a << a`, `h[:k] = h`), and walks each one once per
  collection.
- The bytecode VM's binary operators now match the tree-walker (#213):
  `"ab" * 3` repeats a string (a negative count is an `ArgumentError`),
  `array << x` appends in place and returns the array, and `"a" << "b"`
  concatenates. These used to fail with `TypeMismatch`. Strings built at
  run time by `+`, `*` and `<<` are now owned by the VM, so they are no
  longer leaked.
- The tree-walker binds `*rest`, keyword, `**opts` and `&blk` parameters
  as Ruby does. It used to bind every parameter by position, so
  `def f(*args)` rejected `f(1, 2)`, a keyword parameter received the whole
  keyword hash, and any method with `&blk` rejected calls with a block. A
  missing or unknown keyword raises `ArgumentError`.
- On the VM, a block is lenient about arity as in Ruby (missing arguments
  are `nil`, extra ones dropped) instead of failing with `ArityMismatch`,
  and runs with the `self` of the code that wrote it rather than the method
  that yields to it.
- Compiled locals no longer pile up on the VM's stack when assigned inside
  a loop, and assigning a local inside an `if` branch no longer leaves it
  at the wrong stack slot: each scope now reserves its locals' slots when
  it starts.
- Reading a global variable that was never assigned returns `nil`, as in
  Ruby, instead of failing with an unsupported-node error.
- Reopening a class or module (`class Foo ... end` a second time) now adds to
  the existing one instead of replacing it with a new, empty class, so
  existing instances see methods added or redefined later. Reopening with a
  different superclass raises `TypeError: superclass mismatch for class Foo`,
  and reopening a module as a class (or the other way round) raises
  `TypeError: Foo is not a class` / `is not a module`.
- `class ... end` and `module ... end` evaluate to their body's last value,
  as in Ruby, instead of to the class.
- A class defined inside a block is bound in the enclosing class or top
  level, and a class nested in another class's body is no longer freed when
  that body finishes.
- Redefining a method, or repeating an `attr_*` declaration, no longer leaks
  the method it replaces.
- `zig build test` no longer shows a passing test step under a "failed
  command" heading: the inline-cache benchmark only prints its timings in
  optimized builds.

## [0.0.1] - 2026-11-12

First tagged release: the Fola interpreter, bytecode VM, standard library,
REPL, `folagem` package manager and registry, WASM/WASI backend, and
tooling.

### Added
- Enumerable methods for Array (#206): `min`, `max`, `min(n)`, `max(n)`,
  `minmax`, `min_by`, `max_by`, `sort_by`, `partition`, `tally`,
  `chunk_while`, `slice_when`, `filter_map`, `flat_map`, `grep`, `grep_v`,
  `take`, `drop`, `take_while`, `drop_while`, `each_slice`, `each_cons`,
  `each_with_index`, `each_with_object`, `each_index`, `reverse_each`,
  `cycle`, `each_entry`, `to_a`, `entries`, `to_h`, `to_set`, `inspect`,
  `to_s`, and the aliases `filter`, `find_all`, `detect`, `collect` and
  `collect_concat`. Hash gains `select`/`filter`/`reject` (returning a Hash),
  `each_pair`, `inspect`/`to_s`, `to_h` with a block, and answers `map`,
  `find`, `sum`, `sort_by`, `min_by`, `reduce`, `each_with_index`,
  `each_slice`, `tally` and the rest of Enumerable through its
  `[key, value]` pairs. Finite Ranges pick these up too.
- Iteration methods called without a block return an `Enumerator`, with
  `each`, `with_index`, `with_object`, `next`/`peek`/`rewind`, `to_a`,
  `first`, `size`, `lazy` and the Array methods:
  `[1, 2].map.with_index { |x, i| x * i }`, `(1..4).each_slice(2).to_a`.
- Unary minus (`-x`) and Integer complement (`~x`) on expressions.
- `Kernel#eval(code, binding = nil, file = "(eval)", line = 1)` runs code in the
  caller's scope or a binding's, raising `SyntaxError` for code that doesn't
  parse. `Kernel#open` opens files as `File.open` does, or calls `to_open`.
  `Binding` gains `local_variable_get`, `local_variable_set`,
  `local_variable_defined?` and `source_location`.
- `folagem-registry`, the package registry server for registry.fola.dev: package
  upload API with token authentication and name ownership, full manifest
  validation, SHA-256 content checksums, Ed25519 publisher signatures, semantic
  versioning enforcement per compatibility line, search, and a `verify` command
  that audits stored packages. Deployment files are in `deploy/registry/`
  (systemd, Caddy, Docker).
- `folagem publish` sends a content checksum and, with `FOLAGEM_SIGNING_KEY`,
  a signature; `folagem keygen` creates a signing key. `folagem install` verifies
  checksums and signatures of every download, and `FOLAGEM_REQUIRE_SIGNATURES=1`
  rejects unsigned packages. Downloads without a checksum are now rejected.
  Registry rejections are printed with their reason.
- Standard library reference in `docs/stdlib/`: Kernel and Object, numbers,
  String, Array, Hash, collections, files, processes, time, data formats,
  networking and `Fola::Web`, each listing what is implemented and where
  Fola differs from Ruby, plus Queue, ConditionVariable, Fiber and Ractor
  in `docs/concurrency.md`. Every public declaration in `src/vm/` now has a
  doc comment.
- `zig build check-docs` (part of `zig build test`) fails on an undocumented
  public declaration or a builtin method missing from its reference page.
- `zig build coverage` measures line coverage of `src/vm/` with kcov and
  fails below 90% for the standard library or any module in it
  (`-Dcoverage-threshold`). See CONTRIBUTING.
- Localization and ICU integration for `I18n`. `I18n.l`/`localize` formats
  Dates with `date.formats` and Times and DateTimes with `time.formats`.
  `:default`, `:short`, `:long`, or any `strftime` String, with month and
  day names, `am`/`pm`, and genitive vs. standalone months (Russian,
  Ukrainian, Polish, Czech, Finnish). Data is built in for 22 languages plus
  regional variants, and rails-i18n's translation keys override it.
  `I18n.format_number`, `format_currency`, and `format_percentage` follow
  CLDR: separators, Indian grouping, minimum grouping digits, currency
  patterns and spacing, local vs. international symbols, and per-currency
  precision. They also take Rails-style `precision:`, `delimiter:`,
  `separator:`, `unit:`, `format:`, `negative_format:`, and
  `strip_insignificant_zeros:`, rounding half up on decimal digits.
  `I18n.compare`, `I18n.sort` (with `strength:`, `numeric:`, `case_first:`,
  and `ignore_punctuation:`), `I18n.normalize`, and `I18n.normalized?`
  (NFC/NFD/NFKC/NFKD) use ICU, loaded with `dlopen` like SQLite. Fola finds
  ICU's version-suffixed symbols itself, and raises `I18n::ICUUnavailable`
  when ICU isn't installed. `I18n.icu_version` reports the version. The ICU
  binding is exported to Zig as `fola.icu`. `zig build test-i18n` runs the
  internationalization tests. See `docs/i18n.md`.
- YAML single-line flow collections (`[a, "b", ~]`, `{one: x}`, nested), so
  rails-i18n locale files load their name lists as Arrays.
- Internationalization core (`require 'fola/i18n'`, also `Fola::I18n`).
  `I18n.locale`, `default_locale`, and `with_locale` set the current
  locale. Locale tags are validated, and a missing key falls back to the
  parent locale (`de-CH` → `de`). `I18n.t`/`translate` look up dotted keys.
  They take `scope:`, `default:`, `locale:`, `separator:`, and `raise:`, and
  `%{name}` interpolation. `t!` raises `I18n::MissingTranslationData` for a
  missing key. `count:` picks the plural form by CLDR cardinal rules for
  about 120 languages, including Slavic, Baltic, Arabic, Celtic, and the
  French/Spanish/Portuguese/Italian "many". Float counts use their visible
  decimals, and missing forms fall back to `other`. `I18n.load_path` loads
  YAML and JSON files and directories lazily, and loads them again when
  the path changes. `store_translations` adds translations from code.
  Locale detection: `I18n.system_locale` (from `LC_ALL`/`LC_MESSAGES`/`LANG`/
  `LANGUAGE`), `I18n.negotiate` (`Accept-Language` headers or locale lists
  against the available locales), and `I18n.detect_locale`. Also added:
  `available_locales`, `enforce_available_locales`, `exists?`,
  `plural_category`, `plural_categories`, `reload!`, and the `I18n::*Error`
  hierarchy under `I18n::ArgumentError`. The locale logic is exported to Zig
  as `fola.i18n`. See `docs/i18n.md`.
- Cryptographic primitives and secure random. `Fola::Crypto::SHA256` and
  `SHA512` provide `digest`, `hexdigest`, and `base64digest`.
  `Fola::Crypto::HMAC.digest`, `hexdigest`, and `base64digest(algorithm, key,
  message)` support SHA-256 and SHA-512. `Fola::Crypto::Password.create(password,
  t:, m:, p:)` hashes with Argon2id at OWASP's default cost and a fresh salt,
  and returns a PHC string. `Password.verify(password, hash)` checks a
  password against it. `Fola::Crypto.secure_compare` compares secrets in
  constant time. `Random::Secure` provides `bytes`, `hex`, `base64`,
  `urlsafe_base64`, `alphanumeric`, `uuid`, and `random_number`/`rand` with
  unbiased Integer and Range results, all from the operating system's
  cryptographic RNG. The primitives are also exported to Zig as
  `fola.crypto`. See `docs/crypto.md`.
- Sandbox mode and taint checking (`require 'fola/sandbox'`). Sandbox mode
  denies file changes, processes, network access, FFI, native extensions,
  and SQLite files. Turn it on for a whole program with `fola run
  --sandbox`, `--sandbox-root=DIR`, `--sandbox-writable`, and
  `--allow-net=HOSTS`, or for one block with `Fola::Sandbox.run(root:,
  writable:, network:, safe:)`. A nested policy can only tighten the one
  around it. A root confines all file access, including reads, after `..`
  and symbolic links are resolved. Network allow lists take host names,
  `*.domain` wildcards, IP literals, and ports, and are checked both at name
  lookup and at connect. `ENV` and `ARGV`, and file and socket input when
  `$SAFE >= 1`, are tainted, and taint spreads through String operations.
  `Object#taint`, `untaint`, `tainted?`, and their `trust` aliases are
  available. `$SAFE` levels 1 to 4 reject tainted file names, hosts,
  commands, and code, then file changes and processes, then the network,
  and finally everything sandbox mode denies. `$SAFE` can be raised but not
  lowered. Refused operations raise `SecurityError`. The checks run in a
  wrapper around the interpreter's `std.Io`, so every file, socket, HTTP,
  and process builtin goes through them. See `docs/security.md`.
- Global variable assignment (`$name = value`).
- Logging and observability (`require 'fola/logger'`). `Fola::Logger` writes
  one-line JSON entries (`timestamp`, `level`, `message`, then fields) or
  `format: :text` lines to stdout or a file. Each logger has a level, and a
  global default comes from `FOLA_LOG_LEVEL`. It also supports lazy block
  messages, child loggers with `with(**fields)`, and size-based rotation with
  `max_size:` and `max_files:`. `Fola::Telemetry` records OpenTelemetry
  spans with `in_span` and `start_span`, including attributes, events,
  exceptions, status, and W3C `traceparent` propagation. It exports to
  memory, stdout, or an OTLP/HTTP collector configured by `configure` or the
  `OTEL_*` variables. Log entries written inside a span carry its `trace_id`
  and `span_id`. `Fola::Metrics` provides counters, gauges, and histograms
  with labels in the Prometheus text format. `Fola::Health` runs critical and
  non-critical checks and reports `ok`, `degraded`, or `error`. Both
  `Fola::Health` and `Fola::Metrics` serve Rack endpoints. See
  `docs/observability.md`.
- `folac`, which compiles a Fola program into a single standalone
  executable (`folac --target x86_64-linux --release --static -o myapp
  myapp.fola`). It copies a prebuilt runtime for the target and appends the
  program, so cross-compiling needs no toolchain. Targets are
  `x86_64`/`aarch64` on Linux and macOS, plus `wasm32-wasi` and `web`.
  `--static` links nothing at all (musl), `--release` uses a ReleaseFast
  runtime with its symbols stripped, and `--upx` compresses the executable
  with UPX. `zig build runtimes -Druntime-targets=...` builds the runtimes
  (`zig build` installs this machine's debug ones), `scripts/install.sh`
  installs or uninstalls Fola with them, and `zig build test-native` runs the
  integration tests. `fola build` accepts the same targets and flags.
- Shell completion and terminal UI for `Fola::CLI`. `completion(shell)`
  returns a static bash, zsh, or fish completion script listing a CLI's
  commands, subcommands, switches, and `enum:` values, and
  `completion_command` adds a builtin `completion SHELL` command that
  prints it. `Fola::CLI::Color` colors text (`colorize`, `Color.red`, ...,
  `strip`, `width`), on when stdout is a terminal and `NO_COLOR` is unset
  (`FORCE_COLOR` and `Color.enabled =` override). `Fola::CLI::Table` lays
  out aligned columns in `:plain`, `:ascii`, `:unicode`, or `:markdown`
  style, right-aligning numbers. `Fola::CLI::ProgressBar` (`advance`,
  `progress=`, `finish`, `log`, `iterate`, custom `format:`) and
  `Fola::CLI::Spinner` (`spin`, `update`, `success`, `error`, `stop`, `run`)
  redraw their line in place. Commands get Thor's `say`, `set_color`, and
  `print_table`.
- `Fola::CLI` (`require 'fola/cli'`), a Thor-like framework for command
  line apps. A CLI subclasses `Fola::CLI::Base`; `desc`, `long_desc`, and
  `option` (or `method_option`) describe the next method defined, which
  becomes a command, and `class_option` adds options every command takes.
  Options are `:boolean`, `:string`, `:numeric`, `:array`, or `:hash`, with
  `default:`, `aliases:`, `desc:`, `required:`, `enum:`, and `banner:`; a
  boolean also takes `--no-NAME`. `Class.start(argv = ARGV)` finds the
  command (exactly, through `map`, or by a unique prefix, falling back to
  `default_command`, else `help`), parses switches anywhere in the
  arguments (`--name=value`, `--name value`, aliases, `--` to stop),
  checks the positional arguments against the method's parameters, and
  returns the command's result. Commands read `options` (Symbol keys) and
  `args`. `subcommand "name", OtherCLI` nests a CLI; `no_commands` defines
  helpers. A builtin `help [COMMAND]`, `--help`, and `-h` print usage and
  option tables. Errors under `Fola::CLI::Error` (`UnknownCommandError`,
  `UnknownArgumentError`, `RequiredArgumentMissingError`,
  `MalformattedArgumentError`, `InvocationError`) are printed by `start`,
  which exits 1 when `self.exit_on_failure?` is true. `commands`,
  `all_commands`, and `class_options` expose `Fola::CLI::Command` and
  `Fola::CLI::Option` objects.
- `Fola::DB` associations, validations, scopes, migrations, and connection
  pooling. `has_many`, `belongs_to`, `has_one`, and
  `has_and_belongs_to_many` read related records. Each takes
  `class_name:`, `foreign_key:`, and `join_table:`. `has_many` and
  `has_one` take `dependent:` (`:destroy`, `:delete_all`, `:nullify`). A
  `has_many` relation adds `<<`, `delete`, `clear`, and `create`.
  `belongs_to` adds a writer and is required unless `optional: true`.
  `validates` checks `presence`, `absence`, `format`, `numericality`,
  `length`, `inclusion`, `exclusion`, and `uniqueness`, with `message:`,
  `allow_nil:`, and `allow_blank:`. `validate` takes a method name or a
  block. `save`, `update`, and `create` don't write an invalid record, and
  `save!`, `update!`, and `create!` raise `Fola::DB::RecordInvalid`.
  `record.errors` has `full_messages`, `[]`, `add`, and the rest.
  `scope :name do ... end` names a query that chains on models,
  relations, and associations. `Fola::DB::Migration` subclasses define
  `change` (reversed automatically) or `up` and `down` with
  `create_table` (`t.string`, `t.references`, `t.timestamps`, ...),
  `add_column`, `add_index`, `remove_column`, `rename_column`, and more.
  `Fola::DB.migrate` and `Fola::DB.rollback` apply them in transactions
  and record them in `schema_migrations`. Saving fills in `created_at` and
  `updated_at`. `Fola::DB.connect(path, pool: 5, checkout_timeout: 5)`
  now makes a `Fola::DB::ConnectionPool` that leases each thread its own
  connection, with `with_connection`, `release_connection`, `checkout`,
  `checkin`, and `stat`. It raises `Fola::DB::ConnectionTimeoutError`
  when every connection stays busy.
- `Fola::DB` models and query builder (`require 'fola/db'`), an
  ActiveRecord-style ORM over SQLite. `Fola::DB.connect(path)` opens the
  shared connection. A model subclasses `Fola::DB::Model` and maps to its
  pluralized snake_case table, which `self.table_name =` and
  `self.primary_key =` can override. Its columns come from the table
  itself. Records have column accessors and `save`, `update`, `destroy`,
  and `reload`, plus dirty tracking: `changed?`, `changes`,
  `<column>_changed?`, `<column>_was`, and `previous_changes`.
  `new`, `create`, `find`, `find_by`, and `all` build and fetch records.
  `Fola::DB::Relation` is a lazy, immutable query built with `where`
  (hashes, ranges, arrays, `nil`, SQL with positional or named binds, and
  `where.not`), `order`, `limit`, and `offset`. It reads results with
  `to_a`, `each`, `first`, `last`, `count`, `pluck`, `exists?`, and
  `to_sql`, and writes in bulk with `update_all`, `delete_all`, and
  `destroy_all`. Other methods run on the loaded records. Failures
  raise `Fola::DB::ConnectionNotEstablished`, `RecordNotFound`, or
  `UnknownAttributeError`, all under `Fola::DB::Error`.
- `Fola::Web` templates. `Fola::Web::Template.new(source, path)` (or
  `.load(path)`) is an ERB-like template: `<%= expr %>` (HTML-escaped),
  `<%== expr %>` (raw), `<% code %>`, `<%# comment %>`, `<%%`/`%%>`, and
  `-%>`/`<%-` trimming; a `<% %>` tag alone on its line takes the whole
  line. `#render(locals = {}, scope = nil) { content }` runs it with
  `self` as `scope` and `yield` giving the block's content. Templates
  compile to Fola source (`#src`), parsed once per template and set of
  local names (`Template.cache_size`, `Template.clear_cache`), keeping
  template line numbers in errors. In routes, `render "users/show", user:
  user` renders `views/users/show.erb` inside `views/layout.erb` (when
  present) with the route's `Context` as `self`, so `params`, `request`,
  and instance variables work in templates; the router takes `views
  "dir"` and `layout "name"`/`layout false`, and `render` takes
  `layout:`. Partials rendered from templates get no layout.
  `Fola::Web.escape_html` (`h`) escapes HTML.
- `Fola::Web` WebSockets (RFC 6455). `Request#websocket?` spots an
  upgrade request; `Fola::Web::WebSocket.handshake(env, protocols)` gives
  the 101 response (with `Sec-WebSocket-Accept` and subprotocol
  negotiation) or a 426/400; `websocket(protocols: [...]) { |ws| ... }` in
  a route answers with it. `Fola::Web.handle(app, io)` serves the requests
  on one connection (keep-alive and pipelining included) and runs the
  upgraded WebSocket session. A `Fola::Web::WebSocket` on any IO (a
  `TCPSocket`, or an object with `readpartial` and `write`) has `send`,
  `binary`, `ping`, `receive`, `each`, and `close`; it reassembles
  fragmented messages, answers pings, checks masking, UTF-8, and frame
  limits, and closes with the RFC's status code when the peer breaks the
  protocol (`close_code`). `client: true` masks its own frames.
  `WebSocket.encode_frame` and `decode_frame` expose the framing.
- `Fola::Web` routing and middleware. `Fola::Web::Router.new { ... }` takes
  a routing DSL: `get`/`post`/`put`/`patch`/`delete`/`head`/`options` and
  `route(verbs, path)`, with `:name` parameters (also within a segment,
  `/:name.:ext`) and `*`/`*name` splats. Captures are passed to the block
  and merged into `params`. Route blocks run in a `Fola::Web::Context`
  (`params`, `request`, `response`, `status`, `headers`, `content_type`,
  `body`, `halt`, `redirect`) and may return a String, Integer,
  `[status, body]`, a `Response`, or a triple. A GET route answers HEAD;
  unmatched verbs get a 405 with `allow`; unmatched paths get `not_found`
  or a 404. `Router#use` builds a middleware chain as `Builder#use` does.
  `Fola::Web::Static` (`root:`, `urls:`, `index:`, `cache_control:`) serves
  files and refuses path traversal. After `require 'fola/web'`, a
  top-level `get "/" do ... end` defines routes on `Fola::Web.app`.
- Profiling analysis and reports. `fola run --profile[=PATH]` profiles a
  whole program and writes a text report to stderr, or to `PATH` as an HTML
  page with an SVG flame graph (`.html`) or as collapsed stacks for
  `flamegraph.pl`, inferno and speedscope (`.folded`). Reports list
  *hotspots*: functions with at least 5% of the time in their own code
  (`threshold:`). They also list the hottest sampled stacks and allocations
  by type, with each type's bytes and the function creating most of it.
  `Profile.report`/`print_report` take `format: :text | :html | :collapsed`.
  New: `Profile.save(path)`, `Profile.hotspots`, `Profile.flamegraph`, and
  `types` in `Profile.result`. The text report's "Hotspots" and "Objects
  allocated" sections changed accordingly. See [Profiling](docs/profiling.md).
- `require 'profile'`: the built-in CPU and memory profiler
  (`src/vm/profiler.zig`). `Profile.start`/`Profile.stop`/`Profile.print_report`
  (also `Profile.profile { }`, `Profile.report`, `Profile.result`,
  `Profile.running?` and `Profile.reset`). It tracks the call stack of Fola
  methods and blocks, recording calls and self and total time for each. A
  sampling profiler records the stack at a configurable interval
  (`interval:`, default 1 ms), giving hotspots and collapsed stacks for flame
  graphs. Allocation tracking attributes every runtime-heap allocation to the
  running function, and an object allocation histogram counts instances by
  class. Without the collecting heap (`FOLA_GC=0`), allocations are tracked
  through a wrapper allocator. See [Profiling](docs/profiling.md).
- Browser target: `fola build --target web -o site/app.html app.fola` bundles
  a program into the browser runtime, `zig-out/bin/fola-web.wasm` (`zig build
  web`), and writes the loader `fola.mjs` beside it, plus a page that runs it
  when the output ends in `.html`. `web/fola.mjs` exports `run`/`compile`
  for any page (or Node). It hosts WASI preview 1 in the browser (arguments,
  environment, clocks, randomness, stdout/stderr to callbacks, no filesystem)
  and the JavaScript bridge. The WASI runtime still imports nothing but WASI.
- `require 'js'`: the `JS` module (`src/vm/js.zig`). `JS.global`,
  `JS.document`, `JS.eval`, `JS.function { }` and `JS::Object`, whose unknown
  methods reach the JavaScript object: properties read and set, functions
  called, a block passed as a function, `[]`, `call`, `apply`, `new`,
  `typeof`, `instanceof?`, `to_a`, `each`. Primitives, arrays and hashes
  convert both ways. JavaScript exceptions raise `JS::Error`, and Fola
  exceptions unwind through JavaScript frames. Listeners and timers keep
  calling Fola blocks after the program ends. Errors from those blocks are
  reported to stderr.
- Web playground (`web/playground`, `zig build playground`): an editor with
  Fola highlighting, line numbers and auto-indent, output and status panes,
  a page area programs can draw into, examples (DOM events, a todo list,
  canvas, timers), Ctrl+Enter to run, and shareable links.
- `zig build test-web` (part of `zig build test`): `tests/web_runtime.mjs`
  tests the `JS` module and `fola build --target web` on Node, and the DOM,
  a built page and the playground in headless Chrome.

- WebAssembly target: `fola build --target wasm32-wasi -o app.wasm app.fola`
  compiles a program into a standalone WASI preview 1 module (run it with
  `wasmtime --dir . app.wasm`, or `node tests/wasi_host.mjs`). `zig build`
  installs the runtime it builds on, `zig-out/bin/fola-wasi.wasm` (the
  interpreter compiled for `wasm32-wasi`; `zig build wasm` builds just that,
  `-Dwasm=false` skips it). `src/compiler/wasm.zig` reads and writes the
  WebAssembly binary format: it embeds the script as a passive data segment,
  emits new bytecode for the runtime's payload hooks (`memory.init`/
  `data.drop`), and records a `fola.bundle` custom section. The bare runtime
  also runs `fola-wasi.wasm script.fola` and `fola-wasi.wasm -e CODE`.
- `require 'wasi'`: the `WASI` module, with `WASI::File`/`WASI::Dir`,
  `WASI.args`, `WASI.environ`, `WASI.getenv`, `WASI.preopens`,
  `WASI.clock_time`, `WASI.random_bytes`, `WASI.exit` and `WASI.wasm?`
  (`src/vm/wasi.zig`). It works under `fola run` too, answering from the
  host OS.
- WASI path mapping: in a WASI build, `File`, `Dir`, `FileUtils`, `require`
  and time-zone lookups resolve paths against the host's preopened
  directories (longest prefix, as wasi-libc does), and `File.realpath`/
  `Dir.pwd` have WASI fallbacks.
- `zig build test-wasi` (part of `zig build test`): `tests/wasi_runtime.py`
  runs compiled modules on wasmtime, or on Node when wasmtime is missing.
  See `docs/webassembly.md`.

- Conservative mark-and-sweep heap for `fola run` (`src/vm/gc_heap.zig`):
  unreachable strings, arrays, hashes and objects are now reclaimed instead
  of accumulating until exit (3M `Point.new` calls: 9 GB peak to 14 MB).
  Collection stays off once threads, fibers, actors, FFI or native extensions
  are in use. `FOLA_GC=0`, `FOLA_GC_STATS=1` and `FOLA_GC_STRESS=N` control
  it; see `docs/memory-strategy.md`.
- `bench/`: Fola-vs-Ruby benchmark scripts and `bench/run.sh`, which checks
  each script's output against Ruby before timing it.
- BinaryNode, UnaryNode, IndexNode, RangeNode expression node types
- BinOp and UnOp enums for binary/unary operators
- ElsifBranch helper struct for if/elsif chains
- Doc-comment documenting the full AST type hierarchy
- Builtin `Math` module with `Math.sqrt` (int and float arguments)
- Hash type with 20 core methods: `[]`, `[]=`, `keys`, `values`, `each`,
  `each_key`, `each_value`, `has_key?`, `has_value?`, `delete`, `clear`,
  `merge`, `merge!`, `to_a`, `to_h`, `length`, `size`, `empty?`, `fetch`,
  `dig` (see `src/vm/hash.zig` and the e2e tests in `src/root.zig`)
- Hash literal evaluation (`{a: 1, "b" => 2}`) and `puts`/`print` hash
  rendering in `inspect` form (e.g. `{:a=>1, "b"=>2}`)
- String type with 25 core methods: `+`, `*`, `<<`, `length`, `size`,
  `empty?`, `[]`, `[]=`, `upcase`, `downcase`, `capitalize`, `strip`,
  `lstrip`, `rstrip`, `split`, `include?`, `start_with?`, `end_with?`,
  `gsub`, `sub`, `reverse`, `to_i`, `to_f`, `to_s`, `inspect`, `intern`
  (see `src/vm/string.zig` and the e2e tests in `src/root.zig`)
- String literal binary operators: `"ab" * 2` repetition and `"a" << "b"`
  append (immutably, returning fresh buffers)
- `gsub`/`sub` accept a replacement string or a block (`s.gsub("x") { |m| … }`)
- `to_i`/`to_f` parse leading numbers with signs, bases (`to_i(base)`),
  exponents, and underscores
- `File` class (a subclass of `IO`) with 48 class methods: `new`, `open`
  (with an auto-closing block form), `read`, `binread`, `readlines`,
  `foreach`, `write`, `binwrite`, `exist?`, `exists?`, `file?`,
  `directory?`, `symlink?`, `readable?`, `writable?`, `executable?`,
  `zero?`, `empty?`, `size`, `size?`, `stat`, `lstat`, `mtime`, `atime`,
  `ctime`, `ftype`, `rename`, `delete`, `unlink`, `truncate`, `chmod`,
  `chown`, `symlink`, `link`, `readlink`, `realpath`, `expand_path`,
  `absolute_path`, `absolute_path?`, `basename`, `dirname`, `extname`,
  `split`, `join`, and the `SEPARATOR`/`Separator`/`ALT_SEPARATOR`/
  `PATH_SEPARATOR` constants (see `src/vm/file.zig` and the e2e tests in
  `src/root.zig`)
- `File` instances with `read`, `write`, `print`, `puts`, `<<`, `gets`,
  `readline`, `readlines`, `each_line`, `rewind`, `pos`/`pos=`, `seek`,
  `eof?`, `close`, `closed?`, `size`, `stat`, `mtime`, `truncate`,
  `chmod`, `flush`, `fsync`, `fileno`, `path`, and `inspect`, plus
  `File::Stat` snapshots (`size`, `mode`, `ftype`, `mtime`, `file?`,
  `directory?`, `symlink?`, ...)
- I/O failures raise Ruby-style exceptions: `Errno::ENOENT`,
  `Errno::EACCES`, ... for filesystem errors, and `IOError` for a closed
  stream or the wrong access mode
- `Dir` class: `pwd`/`getwd`, `chdir` (restoring the old directory after
  a block), `home`, `tmpdir`, `entries`, `children`, `each_child`,
  `foreach`, `glob`/`[]` (`*`, `?`, `[a-z]`, `{a,b}`, recursive `**/`, a
  trailing `/` for directories only, and `File::FNM_DOTMATCH`), `mkdir`,
  `rmdir`/`delete`/`unlink`, `exist?`, `empty?`, and `mktmpdir` (which
  removes the directory after a block) (see `src/vm/dir.zig`)
- `FileTest` module: `exist?`, `file?`, `directory?`, `symlink?`,
  `readable?`, `writable?`, `executable?`, `zero?`, `empty?`, `size`,
  `size?`
- `FileUtils` module: `pwd`, `cd`, `mkdir`, `mkdir_p`/`makedirs`/`mkpath`,
  `rmdir`, `rm`/`remove`, `rm_f`, `rm_r`, `rm_rf`/`rmtree`, `touch`,
  `cp`/`copy`, `cp_r`, `mv`/`move`, `ln`/`link`, `ln_s`/`symlink`, `ln_sf`,
  `copy_file`, and `compare_file`/`identical?`/`cmp`. Each takes one path or
  an array of paths, and an optional trailing `{force: true}`/`{mode: 0700}`
  options hash
- `Pathname` class (and `Kernel#Pathname`): `+`/`/`/`join`, `==`,
  `absolute?`, `relative?`, `root?`, `basename`, `dirname`, `parent`,
  `extname`, `split`, `cleanpath`, `sub_ext`, `each_filename`,
  `expand_path`, `realpath`, `children`, `entries`, `glob`, `mkpath`,
  `rmtree`, plus `File`'s queries and I/O (`exist?`, `read`, `write`,
  `each_line`, `open`, `stat`, ...) on its path. `File`, `Dir`, and
  `FileUtils` accept a `Pathname` anywhere they take a path
- `Tempfile` class: `new(basename = "", tmpdir = Dir.tmpdir)` (a prefix or
  a `[prefix, suffix]` pair) opens a fresh `0600` file for reading and
  writing, with every `File` instance method plus `unlink`/`delete`,
  `close(unlink_now)`, `close!`, `open`, and `length`; `Tempfile.open`
  closes it after a block and `Tempfile.create` deletes it
- `require` of `"fileutils"`, `"pathname"`, `"tempfile"`, and `"tmpdir"`
  (all builtin, so a no-op returning `true`); any other feature raises
  `LoadError`
- Socket classes in Ruby's hierarchy (`BasicSocket < IO`, `IPSocket`,
  `TCPSocket`, `TCPServer < TCPSocket`, `UDPSocket`, `Socket`), available
  after the builtin `require "socket"` (see `src/vm/socket.zig` and the
  e2e tests in `src/root.zig`):
  - `TCPSocket.new`/`open(host, port)` with `read`, `read(n)`,
    `readpartial`, `recv`, `gets`, `readline`, `readlines`, `each_line`,
    `eof?`, `write`, `print`, `puts`, `<<`, `send`, `close_read`,
    `close_write`, `shutdown`, `addr`, `peeraddr`, `fileno`, `close`,
    `closed?`, and `inspect`
  - `TCPServer.new`/`open([host,] port)` (port `0` picks a free port)
    with `accept`, `addr`, `listen`, and `close`
  - `UDPSocket.new(family = Socket::AF_INET)` with `bind`, `connect`,
    `send(mesg, flags[, host, port])`, `recv`, `recvfrom`, `addr`, and
    `peeraddr`
  - `Socket.tcp(host, port)`, `Socket.gethostname`, `Socket.getaddress`,
    and the `AF_INET`/`AF_INET6`/`SOCK_STREAM`/`SOCK_DGRAM`/`IPPROTO_*`
    constants
  - The `open` and `Socket.tcp` block forms close the socket afterward
  - Network failures raise `Errno::ECONNREFUSED`, `Errno::EADDRINUSE`,
    ..., `SocketError` for an unresolvable host, `EOFError` from
    `readpartial`/`readline` at end of stream, and `IOError` on a closed
    socket
- `URI` module and classes (`URI::Generic`, `URI::HTTP < URI::Generic`,
  `URI::HTTPS < URI::HTTP`), available after the builtin `require "uri"`
  (see `src/vm/uri.zig` and the e2e tests in `src/root.zig`):
  - `URI.parse`/`Kernel#URI` with `scheme`, `userinfo`, `user`,
    `password`, `host`, `hostname`, `port` (defaulting to the scheme's),
    `path`, `query`, `fragment`, `opaque`, `request_uri`, `default_port`,
    `absolute?`, `relative?`, `to_s`, `inspect`, `==`, `normalize`, and
    setters for each component
  - `URI.join`, `URI#merge`/`+` (RFC 3986 reference resolution), and
    `URI::HTTP.build`/`URI::HTTPS.build` from a Hash of components
  - `URI.encode`/`decode` (the old `URI.escape`/`unescape`, also
    available under those names), `encode_www_form_component`,
    `decode_www_form_component`, `encode_uri_component`,
    `decode_uri_component`, `encode_www_form`, and `decode_www_form`
  - Malformed URIs raise `URI::InvalidURIError`, a relative join base
    `URI::BadURIError`, and a bad `%` escape `ArgumentError`
- `Net::HTTP` client, available after the builtin `require "net/http"`
  (or `"net/https"`), backed by `std.http.Client` so both `http` and
  `https` work and chunked or gzip/deflate bodies arrive decoded (see
  `src/vm/http.zig`):
  - `Net::HTTP.get`, `get_response`, `get_print`, `post`, `post_form`,
    and `put`, taking a URI (or `get(host, path, port)`)
  - `Net::HTTP.new(host, port)`/`start(host, port, use_ssl: ...)` sessions
    with `get`, `head`, `post`, `put`, `patch`, `delete`, `options`,
    `send_request`, `request(req[, body])`, `start`/`finish`,
    `started?`, `use_ssl=`, and the timeout accessors (stored but not
    enforced); the `start` block form finishes the session afterward
  - Request classes `Net::HTTP::Get`/`Head`/`Post`/`Put`/`Delete`/
    `Patch`/`Options` (`new(path_or_uri, headers = nil)`) with `[]`,
    `[]=`, `add_field`, `delete`, `key?`, `get_fields`, `each_header`,
    `to_hash`, `body=`, `set_form_data`, `content_type=`, and
    `basic_auth`
  - Responses of the matching `Net::HTTPResponse` subclass
    (`Net::HTTPOK < Net::HTTPSuccess`, `Net::HTTPNotFound <
    Net::HTTPClientError`, ...) with `code`, `message`, `http_version`,
    `body`, `read_body`, the header readers, `content_type`,
    `content_length`, and `value`; redirects are returned, not followed
  - Each request opens its own connection. Connection failures raise
    `Errno::ECONNREFUSED`/`SocketError` ("Failed to open TCP connection
    to ..."), TLS failures `OpenSSL::SSL::SSLError`, and `value` on a
    non-2xx response `Net::HTTPClientException`/`Net::HTTPFatalError`/...
- Bare keyword arguments (`f(a, use_ssl: true)`) are passed as a trailing
  Hash argument
- `Time` class with nanosecond precision (see `src/vm/time.zig` and the
  e2e tests in `src/root.zig`):
  - `Time.now`, `Time.new(year, month, day, hour, min, sec, zone)` (a
    Float `sec`, a month name, day overflow into the next month, and the
    `"2026-09-30 21:09:04 +03:00"` string form), `Time.at(seconds,
    subsec, unit)`, `Time.utc`/`gm`, and `Time.local`/`mktime`; each
    `Time.now`/`new`/`at` takes an `in:` zone
  - `year`, `month`/`mon`, `day`/`mday`, `hour`, `min`, `sec`,
    `usec`/`tv_usec`, `nsec`/`tv_nsec`, `wday`, `yday`, `sunday?` ...
    `saturday?`, `to_i`/`tv_sec`, `to_f`, `to_a`, `to_s`, and `inspect`
  - `strftime` with the usual conversions (`%Y %m %d %H %M %S %L %N %z
    %:z %Z %A %a %B %b %j %p %s %F %T %c %U %W %G %V`, ...), the `-`, `_`,
    `0`, `^`, and `#` flags, and widths; plus `iso8601`/`xmlschema`,
    `ctime`/`asctime`, `httpdate`, and `rfc2822`/`rfc822`
  - `+`/`-` with seconds (Integer or Float), `time - time` as a Float,
    `<=>`, `==`, `eql?`, `<`, `>`, `<=`, `>=`, and `round`/`floor`/`ceil`
  - Zones: `utc?`/`gmt?`, `utc_offset`/`gmt_offset`/`gmtoff`, `zone`,
    `dst?`/`isdst`, `utc`/`gmtime` and `localtime` (in place),
    `getutc`/`getgm` and `getlocal`; zone arguments are `"+HH:MM"`,
    `"UTC"`/`"Z"`, military letters, or an offset in seconds
  - The local zone follows `TZ` (a zoneinfo name, a TZif path, or a POSIX
    rule such as `EST5EDT,M3.2.0,M11.1.0`), falling back to
    `/etc/localtime`, then UTC; a TZif file's footer rule covers dates
    past its last transition
  - Bad arguments raise `ArgumentError` ("argument out of range", "time +
    time?" is a `TypeError`), and a time that overflows `RangeError`
  - `require "time"` is a builtin no-op
- `Date` and `DateTime` classes (see `src/vm/date.zig` and the e2e tests
  in `src/root.zig`, whose expected output is Ruby's), on the proleptic
  Gregorian calendar:
  - `Date.new`/`civil` (negative months and days count from the end),
    `Date.today`, `DateTime.now`, `Date.jd`, `Date.ordinal`,
    `valid_date?`/`valid_civil?`/`valid_ordinal?`/`valid_jd?`, `leap?`/
    `gregorian_leap?`, and `DateTime.new(y, m, d, h, min, sec, offset)`
  - `Date.parse`/`DateTime.parse` (ISO 8601, `dd/mm/yyyy`, month names,
    RFC 2822, compact digits, and a time with a zone), `strptime` with the
    usual conversions, and `iso8601`/`rfc3339`/`xmlschema`
  - `year`, `month`/`mon`, `day`/`mday`, `wday`, `yday`, `jd`, `mjd`,
    `cwday`/`cweek`/`cwyear`, `leap?`, `sunday?` ... `saturday?`; on a
    `DateTime` also `hour`, `min`/`minute`, `sec`/`second`,
    `sec_fraction`, `offset`, `zone`, and `new_offset`
  - `+`/`-` with days (Integer, Float, or Rational), `date - date` as a
    Rational, `>>`/`<<`, `next_day`/`prev_day`/`next_month`/`prev_month`/
    `next_year`/`prev_year`/`next`/`succ`, `<=>` (with a Date or an
    astronomical Julian Day), `==`, `===`, `eql?`, comparisons, and
    `upto`/`downto`/`step`
  - `to_s`, `inspect` (Ruby's `#<Date: ... ((2461314j,0s,0n),+0s,2299161j)>`
    form), `strftime`, `httpdate`, `rfc2822`, `ctime`, and the conversions
    `to_date`/`to_datetime`/`to_time`, plus `Time#to_date`/`to_datetime`
  - `Date::Error` (an `ArgumentError`), `Date::MONTHNAMES`/
    `ABBR_MONTHNAMES`/`DAYNAMES`/`ABBR_DAYNAMES`/`ITALY`, and
    `require "date"` is a builtin no-op
- `Process` module (see `src/vm/process.zig`): `pid`, `ppid`, `uid`,
  `gid`, `euid`, `egid`, `exit`, `exit!`, `abort`, `fork` (with or without
  a block), `spawn([env,] command... [, chdir:])`, `wait`/`waitpid`/
  `wait2`/`waitpid2` (with `Process::WNOHANG`), `last_status`, `kill`
  (signal names or numbers), and `clock_gettime` with the
  `CLOCK_REALTIME`/`MONOTONIC`/`PROCESS_CPUTIME_ID`/`THREAD_CPUTIME_ID`
  clocks and units; a reaped child is a `Process::Status` (`pid`,
  `exitstatus`, `success?`, `exited?`, `signaled?`, `termsig`, `stopped?`,
  `stopsig`, `to_i`). Failures raise `Errno::ECHILD`/`ESRCH`/`EPERM`/
  `EINVAL`/`ENOENT`
- `Process.exec`/`Kernel#exec([env,] command... [, chdir:])`, replacing
  the process with a program (arguments as for `spawn`; the `EXIT` trap
  doesn't run)
- `Signal` module (see `src/vm/process.zig`): `Signal.list` (`"EXIT" => 0`
  and every signal name without `SIG`), `Signal.signame`, and
  `Signal.trap`/`Kernel#trap(signal, command)` or `trap(signal) { |signo|
  ... }`, returning the previous handler. The signal is a number, a String,
  or a Symbol, with or without `SIG`; the command is `"IGNORE"`/`"SIG_IGN"`/
  `""`/`nil`, `"DEFAULT"`/`"SIG_DFL"`, `"SYSTEM_DEFAULT"`, or `"EXIT"`.
  Handlers run between statements after the signal arrives, against the
  top-level scope. `trap("EXIT")` (signal 0) runs when the script ends,
  through `exit`/`abort`, on an uncaught exception, or at the end of a
  forked block, but not on `exit!`. Reserved signals (`SEGV`, `BUS`, `ILL`,
  `FPE`, `VTALRM`) raise `ArgumentError`, and `KILL`/`STOP`
  `Errno::EINVAL`
- Loading code (see `src/compiler/loader.zig`): `Kernel#require(feature)`
  loads a file once, searching each `$LOAD_PATH` directory for `feature`
  as given with a `.fola`/`.rb` extension, else with `.fola` then `.rb`
  appended (an absolute, `./`, `../`, or `~` path is used directly). It
  returns `false` once `$LOADED_FEATURES` holds the file's real path, and
  records builtin libraries (`time`, `socket`, ...) as `"time.rb"`.
  `Kernel#load(path)` runs a file every time, searching `$LOAD_PATH` and
  then the current directory (a user-defined `load` method wins). A loaded
  file's methods and classes join the program's; its locals don't. A
  missing file raises `LoadError`, and a parse error or unsupported
  construct raises `SyntaxError` (`path:line: message`)
- `$LOAD_PATH` (`$:`, `$-I`), seeded by `fola run -I dir` (repeatable, also
  `-Idir`) and then the colon-separated `$FOLALIB`; `$LOADED_FEATURES`
  (`$"`); `$0`/`$PROGRAM_NAME`
- `DATA`: the main script opened as a `File` positioned just past its
  `__END__` line (undefined without one, and for required files)
- `ENV`, from the process environment: `[]`, `[]=`/`store` (`nil`
  unsets), `fetch`, `key?`/`has_key?`/`include?`/`member?`, `delete`,
  `update`/`merge!`, `to_h`, and the other Hash methods; spawned children
  get the current `ENV`
- `ARGV`, the arguments after the script path in `fola run <file> ...`
- `Rational#to_i`, `to_f`, `to_r`, `inspect`, and `==`, and `puts`/`p`
  show a Rational as `3/4`/`(3/4)`
- Advanced data structures (see `src/vm/collections.zig` and the e2e tests
  in `src/root.zig`). Elements are ordered by `<=>`, and incomparable
  ones raise `ArgumentError` ("comparison of Integer with String failed"):
  - `Heap`, `MinHeap`, and `MaxHeap` (binary heaps, O(log n) `push`/`pop`):
    `new(items = [])`, or `Heap.new { |a, b| ... }` with a block answering
    whether `a` comes out first (or `a <=> b`); `push`/`<<`/`insert`/`add`,
    `pop`, `peek`/`top`, `size`/`length`/`count`, `empty?`, `clear`,
    `to_a` (in pop order), and `include?`/`member?`. Equal elements come
    out first in, first out
  - `PriorityQueue.new(:max)` (the default) or `.new(:min)`:
    `push(item, priority)`, `pop`, `pop_with_priority`, `peek`,
    `peek_priority`, `to_a`, `include?`, `size`, `empty?`, and `clear`;
    equal priorities come out first in, first out
  - `SortedSet.new(items = [])` (binary search, O(log n) lookups): `add`/
    `<<`, `add?`, `delete`/`delete?`, `include?`/`member?`, `first(n)`/
    `min`, `last(n)`/`max`, `shift`/`pop` (smallest/largest), `floor`,
    `ceil`, `between(lo, hi)`, `each`, `to_a`, `size`, `empty?`, `clear`
  - `SortedMap.new(hash = {})`, ordered by key: `[]`, `[]=`/`store`,
    `fetch` (with a default or block, else `KeyError`), `delete`, `key?`/
    `has_key?`/`include?`/`member?`, `keys`, `values`, `first`/`last`
    (`[key, value]`), `min_key`/`max_key`, `floor`/`ceil`, `between(lo,
    hi)`, `each`/`each_pair`, `to_a`, `to_h`, `size`, `empty?`, `clear`
  - `LRUCache.new(capacity)` with O(1) access and eviction of the least
    recently used entry: `[]`/`get` (marks it used), `peek`/`key?` (don't),
    `[]=`/`set`/`store`, `fetch` (a miss returns the default or block value
    without storing it), `getset(key) { ... }` (a miss stores the block
    value), `delete`, `capacity`/`max_size` and `capacity=`/`max_size=`/
    `resize`, and `keys`/`values`/`to_a`/`each`, most recently used first
  - `Trie.new(words = [])` or `Trie.new(hash)`: `insert`/`add(word, value =
    true)`, `[]=`, `<<`/`push`, `[]`/`get`, `include?`/`key?`/`member?`,
    `start_with?`/`prefix?`, `with_prefix`/`words_with_prefix`/
    `keys_with_prefix`, `count_prefix` (O(prefix length)),
    `longest_prefix(text)`, `delete` (pruning empty branches),
    `words`/`keys`/`to_a`, `values`, `to_h`, and `each`, in lexicographic
    order
- `JSON` (see `src/vm/json.zig` and the e2e tests in `src/root.zig`;
  `require "json"` is accepted but not needed):
  - `JSON.parse(source, symbolize_names: true, max_nesting: 100,
    allow_nan: false)`, a recursive-descent parser over a small lexer.
    Objects become Hashes keyed by Symbol (unlike Ruby's String keys, so
    `JSON.parse(JSON.generate(h)) == h` for a symbol-keyed Hash; pass
    `symbolize_names: false` for String keys), numbers become Integers
    (big integers past 64 bits) or Floats, and `\uXXXX` escapes, including
    surrogate pairs, decode to UTF-8. Malformed input raises
    `JSON::ParserError` ("unexpected token at '...'", "unexpected end of
    input"), and nesting past `max_nesting` (`false` for no limit) raises
    `JSON::NestingError`
  - `JSON.generate(obj, opts = nil)` and `JSON.pretty_generate(obj, opts =
    nil)`, with Ruby's `indent:`, `space:`, `object_nl:`, `array_nl:`,
    `max_nesting:`, and `allow_nan:` options. Symbol keys and values are
    written as strings, other keys in `to_s` form, and Floats as Ruby
    writes them (`1.0`, `1.0e+20`). NaN and infinities raise
    `JSON::GeneratorError` unless `allow_nan: true`
  - `#to_json(opts = nil)` on every value. An object that defines
    `to_json` is serialized through it, else as its `to_s` string
  - `JSON::JSONError`, `JSON::ParserError`, `JSON::NestingError`, and
    `JSON::GeneratorError`, nested as in Ruby
- SQLite binding, available after the builtin `require "sqlite3"` (see
  `docs/databases.md`). `libsqlite3` is loaded at runtime with `dlopen`, so
  building Fola needs no SQLite headers
  - `SQLite3::Database.new`/`open(path, readonly:, results_as_hash:)`,
    with a block form that closes the database
  - `execute`/`query` (positional, Array, or named Hash binds; rows as
    Arrays or Hashes, yielded to a block when given), `execute_batch`,
    `get_first_row`, `get_first_value`, `last_insert_row_id`, `changes`,
    `transaction` (rolled back when its block raises), `commit`,
    `rollback`, `transaction_active?`, `close`, `closed?`
  - `prepare` returning a `SQLite3::Statement` with `execute`,
    `bind_params`, `columns`, `column_count`, `reset!`, `close`, `closed?`
  - Failures raise the sqlite3 gem's classes (`SQLite3::SQLException`,
    `SQLite3::ConstraintException`, `SQLite3::CantOpenException`, ...),
    all under `SQLite3::Exception`
- Redis client, available after the builtin `require "redis"`, speaking
  RESP2 over TCP (see `docs/databases.md`)
  - `Redis.new(host:, port:, db:, username:, password:, url:)`; the
    connection opens lazily on the first command and reopens after `close`
    or a lost connection
  - `get`, `set` (`ex:`, `px:`, `nx:`, `xx:`), `mget`, `del`, `exists`,
    `exists?`, `incr`, `decr`, `incrby`, `decrby`, `expire`, `ttl`, `keys`,
    `lpush`, `rpush`, `lpop`, `rpop`, `llen`, `lrange`, `ping`, `echo`,
    `select`, `dbsize`, `flushdb`, and a raw `call`
  - `Redis::CannotConnectError`, `Redis::ConnectionError`,
    `Redis::CommandError`, and `Redis::ProtocolError`, nested as in redis-rb
- `Thread` and `Mutex`, running each thread on its own OS thread under a
  global interpreter lock (see `docs/concurrency.md` and `src/vm/thread.zig`)
  - `Thread.new`/`start`/`fork(*args) { ... }`, `Thread.current`,
    `Thread.main`, `Thread.list`, `Thread.pass`, `Thread.exit`, and
    `Thread::Mutex`
  - `Thread#join(limit = nil)`, `value` (both re-raise the thread's
    exception), `kill`/`terminate`/`exit`, `alive?`, `status`, `stop?`,
    `wakeup`, `run`, `name`/`name=`, and `inspect`
  - Thread-local storage: `Thread#[]`, `[]=`, `key?`, `keys`, and
    `thread_variable_get`/`thread_variable_set`/`thread_variable?`/
    `thread_variables`
  - `Mutex#lock`, `unlock`, `try_lock`, `locked?`, `owned?`, and
    `synchronize`, raising `ThreadError` for recursive locking and bad
    unlocks; a thread that dies holding a mutex releases it
  - Scheduling: a busy thread hands the GIL on after a fixed quantum of
    evaluated nodes, and `join`, `sleep`, and a contended `Mutex#lock` run
    without it; threads still running when the program ends are killed
- `Kernel#sleep(duration = nil)`
- Compound assignment to locals and instance variables (`x += 1`,
  `@n *= 2`, ...)
- `&:name` block arguments (`threads.each(&:join)`)
- `Integer#times` without a block returns the Array `[0, ..., n - 1]`

### Changed
- A block with two or more parameters spreads a yielded Array across them,
  as in Ruby (`[[1, :a]].each { |n, s| }`), and a Hash block with a single
  parameter now receives the `[key, value]` pair instead of the key.
- `Kernel#binding` captures the scope live instead of copying its locals:
  changes on either side are visible on the other, including after the
  capturing method returns. `Binding#local_variables` now includes the locals a
  block closes over.
- In a WASI build, threads, fibers, ractors, `fork`/`spawn`/`kill`/`wait`,
  signals, FFI, native extensions and SQLite raise Ruby exceptions
  (`ThreadError`, `NotImplementedError`, `LoadError`, ...) instead of failing
  to compile. Process errors gain an `Unsupported` case (Ruby's
  `NotImplementedError`).
- Faster tree-walking evaluator: calls on instances and classes defined by
  the program dispatch straight to the user's method instead of testing every
  builtin type first; Integer and Float arithmetic and comparisons have an
  inline fast path; scope locals are stored in a small ordered list; calls
  with up to 8 arguments don't allocate; and the coverage hook is free when
  coverage is off. `objects` runs about 3.4x faster, `fib` about 1.4x.
- `fola run` no longer allocates runtime values from the process arena,
  where freed memory was never reused.
- Assigning to a local inside a block updates the variable of that name in
  the scopes the block closes over, as in Ruby, rather than creating a
  block-local one
- Block, method, and class-body scopes are heap-allocated, so a thread's
  block can outlive the frame it was created in
- `Array#==` and `Hash#==` compare contents (element by element, and
  key/value pairs in any order) rather than identity, as in Ruby, and so
  do `include?`, `index`, and the other methods built on `==`
- `require` looks a feature up on `$LOAD_PATH` before falling back to a
  builtin library, so a `json.fola` (or `uri.rb`, ...) there shadows the
  builtin, as in Ruby
- Renamed MethodCallNode to CallNode
- Renamed MethodDefNode to DefNode
- Renamed HashElement to HashPair
- IfNode now includes elsif_branches: []ElsifBranch field
- Updated translator.zig to use renamed node types
- `fola run` writes stdout in streaming mode, so output redirected to a
  file interleaves correctly with what spawned or forked children write

### Fixed
- A scope kept alive past its frame (by a `Thread` block or a `Binding`) no
  longer keeps pointers to that frame's return slot, arguments and block, so
  `return`/`yield`/`super` run in it later can't touch freed stack memory.
- A Float beyond the 64-bit range no longer crashes `to_i`, `round`,
  `floor`, `ceil`, `truncate`, or `divmod`; the result is a big Integer
  (`1e20.to_i # => 100000000000000000000`).
- `Integer#<<` and `#>>` follow Ruby: a left shift past 64 bits gives a
  big Integer instead of crashing or wrapping, a right shift rounds toward
  negative infinity and saturates at 0 or -1, and a negative count shifts
  the other way.
- Regexp now supports the `\A`, `\z`, and `\Z` string anchors (`\A` used to
  match a literal `A`), `\b` and `\B` word boundaries, `\h` and `\H` hex
  digits, and `{n}`, `{n,}`, `{,m}`, and `{n,m}` repetition. A `{` that
  doesn't start a valid count still matches literally, as in Ruby.
- Integer Ranges work as values. They have `begin`, `end`, `first`, `last`,
  `min`, `max`, `size`, `sum`, `exclude_end?`, `include?`, `member?`,
  `cover?`, `===`, `each`, `step`, `to_a`, and `to_s`, and they print as
  `1..4`. The Enumerable methods Array supports (`all?`, `any?`, `map`,
  `select`, `reduce`, `count`, ...) work on finite Ranges. Endless Ranges
  (`1..Float::INFINITY`) answer `first(n)` and membership. `to_a` on one
  raises `RangeError`. Before, a Range only answered `lazy`.
- `Array#sum` with a block now adds the block's results instead of ignoring
  the block.
- A Regexp literal (or `MatchData`) made inside a class or method body is a
  `Regexp` everywhere. Before, it belonged to a copy of the class private to
  that scope, so `=~`, `match`, and `format:` validations rejected it
  elsewhere with a type mismatch.

[Unreleased]: https://github.com/kamalogudah/fola/compare/0.0.3...HEAD
[0.0.3]: https://github.com/kamalogudah/fola/compare/0.0.2...0.0.3
[0.0.2]: https://github.com/kamalogudah/fola/compare/0.0.1...0.0.2
[0.0.1]: https://github.com/kamalogudah/fola/releases/tag/0.0.1
