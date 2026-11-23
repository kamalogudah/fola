# Running ruby/spec

Current results: [ruby_spec_status.md](../ruby_spec_status.md).

fola vendors [ruby/spec](https://github.com/ruby/spec) (`vendor/ruby-spec`) and
[ruby/mspec](https://github.com/ruby/mspec) (`vendor/mspec`, kept for
reference: it defines what the shim has to imitate) as git submodules, so the
Ruby specification suite doubles as a measure of how much of Ruby fola runs.

```sh
git submodule update --init vendor/ruby-spec vendor/mspec
zig build

fola spec --mspec vendor/ruby-spec/core/array/first_spec.rb   # one file
fola spec --mspec vendor/ruby-spec/core/array                 # a directory
scripts/rubyspec.py                                           # core + language
scripts/rubyspec.py vendor/ruby-spec/core/string --markdown /tmp/report.md
```

## How it works

`fola spec --mspec` doesn't run ruby/spec's own runner (MSpec is a large Ruby
program fola can't run yet). It loads `src/mspec/shim.rb`, a small MSpec
imitation written in the language itself, then each spec file on the tree
walker, then runs the registered examples. Output, per file:

```
MSPEC-RESULT vendor/ruby-spec/core/array/first_spec.rb passed=10 failed=1 errored=4
MSPEC-FAIL  <group> <example> :: <expectation message>
MSPEC-ERROR <group> <example> :: <exception class>: <message>
MSPEC-LOADWARN <file> :: <fixture>  :: <why a required file did not load>
MSPEC-LOADERROR <file> :: <why the file did not load at all>
```

* **failed**: an expectation was not met (`ExpectationNotMetError`).
* **errored**: anything else was raised: usually a method, constant or syntax
  fola doesn't have yet. This is the useful number.
* A `require_relative` that fails (usually `fixtures/classes`) doesn't stop the
  file: it is reported as `LOADWARN`, and the examples that need the fixture
  fail on their own. A `describe` body that raises is reported as one errored
  example. Only a syntax error in the spec file itself is a `LOADERROR`.
* `spec_helper` is provided by the shim.

`scripts/rubyspec.py` runs one `fola spec --mspec` process per file (a crash or
hang costs one file), aggregates, and prints:

* files by outcome (`pass`, `partial`, `loaderror`, `timeout`, `crash`);
* examples passed, failed and errored, over the files that loaded;
* the most common reasons files don't load and examples fail;
* a table by area (`core/array`, `language/...`).

`--json FILE` keeps the per-file results; `--markdown FILE` keeps the report.

## What the shim covers

Guards are real: the shim reports Ruby 3.4.0 on `x86_64-linux` (64-bit).
`ruby_version_is` (version or Range of versions), `ruby_bug`, `platform_is`
and `platform_is_not` (OS names, `c_long_size:`, `pointer_size:`) run or skip
their block accordingly.

`describe`/`context`/`it`, `before`/`after` (`:each` and `:all`), shared examples
(`describe :name, shared: true`, `it_behaves_like`), `x.should == y` and the
other operators, predicate forms (`x.should.equal?(y)`, `.should_not.include?(z)`),
`.should.raise(Error)`, the `equal`, `eql`, `be_nil`, `be_true`, `be_false`,
`be_kind_of`, `be_an_instance_of`, `be_empty`, `be_close`, `be_nan`,
`raise_error`, `be_computed_by` matchers, `Integer()`, `ScratchPad`, `bignum_value`, and the version and
platform guards (`ruby_version_is`, `platform_is`, ...; every version is
treated as matching, every guarded block runs).

Not yet: `complain`/`output` matchers and `ruby_exe` (fola has no `$stdout`/`$stderr`
objects to capture and no subprocess primitive such as `system`/`IO.popen`). Specs that use them
show up as errored with `mspec helper missing: <name>`; those are gaps in the
shim, not in fola.

## What the evaluator needed

Running the shim needed `&block` pass-through, `instance_eval`/`instance_exec`
with a block, `lambda`/`proc`/`->`, `require_relative` on the tree walker, and
a copy of the block kept for `&block` parameters. Under `--mspec` the
evaluator still sends `should`/`should_not` on built-in values to the shim's
`mspec_should`/`mspec_should_not`, from before reopening `Object` worked on
built-in values.
