# FolaSpec DSL

Run project specs with `fola spec`. By default it discovers
`spec/**/*_spec.fola`, sorts paths, and executes the registered examples.
Pass files or directories to select specs:

```sh
fola spec
fola spec spec/calculator_spec.fola
fola spec --no-color spec/unit
zig build test-spec
```

Failures produce exit status 1; successful runs produce status 0. Output uses
green for passing examples and red for failures. `--no-color` or `NO_COLOR`
disables ANSI colors. Definition and parse errors stop the command.

```ruby
class Calculator
end

describe Calculator do
  it "adds two numbers" do
    expect(1 + 1).to eq(2)
  end

  context "with a starting value" do
    let(:initial) { 10 }
    subject(:result) { initial + 2 }

    before { @calls = 0 }
    after { @calls = nil }

    it "shares the subject and its name" do
      expect(result).to eq(12)
      expect(subject).to eq(result)
    end
  end
end
```

`describe` and `context` accept a string or class and register a group.
Groups can nest without a fixed depth limit. `it` accepts a description and
block. Definition blocks run first; examples run afterward in registration
order, including nested groups. Hooks and helpers declared later in a group
are available to all its examples.

`before` and `before(:each)` run before every example, from outer to inner
groups and in declaration order. `after` and `after(:each)` run from inner
to outer groups, reversing declaration order within each group. Every teardown
hook runs even when setup, the example, or another teardown hook fails. A
failed setup skips the example body; later examples still run. Other hook
scopes are rejected.

`let(:name) { ... }` defines a lazy helper. Each example gets its own memoized
values, including `nil` and `false`, and its own instance variables shared with
its hooks. Nested groups inherit helpers and can override them. Recursive helper
dependencies fail the example. Ordinary captured variables and globals retain
the language's usual sharing behavior.

`subject { ... }` defines a lazy subject. `subject(:name) { ... }` also exposes
it as `name`; both accesses share one memoized value. Without an explicit
subject, a class description supplies a memoized instance created by `.new`.
Nested string descriptions inherit that class, accessible as `described_class`.
A top-level string description supplies the default subject value.

A script can also use `require "folaspec"`, define groups, then call
`FolaSpec.run`. It prints results and returns `true` if all examples pass;
the caller controls the script's exit status. The command loads the DSL
implicitly. Declarations inside examples are rejected.

Matchers support `to`, `not_to`, and the alias `to_not`:

```ruby
expect([1, 2]).to eq([1, 2])
expect(nil).to be_nil
expect(true).to be_true
expect(false).to be_false
expect(3.14).to be_within(0.01).of(3.14)
expect([2, 1, 2]).to match_array([1, 2, 2])
expect([1, 2, 3]).to include(1, 3)
expect("hello world").to include("hello", "world")
expect({name: "Fola", version: 1}).to include(:name)
expect({name: "Fola", version: 1}).to include({name: "Fola"})
expect { raise "boom" }.to raise_error(RuntimeError, "boom")
expect { 1 + 1 }.not_to raise_error
```

`eq` uses value equality, including nested arrays and hashes. Boolean matchers
require the exact boolean value. `be_within` uses an inclusive, nonnegative,
finite tolerance. `match_array` ignores order but preserves duplicate counts.
`include` checks every supplied item: array elements, string substrings, or hash
keys and key/value subsets. `raise_error` accepts no arguments, an exception
class, an exact message string, or a class and message. Class checks include
subclasses. It consumes language exceptions raised by the block; interpreter
and infrastructure errors still fail the example.

Mocks and stubs are scoped to each example, including its hooks:

```ruby
describe "service" do
  let(:service) { Service.new }

  before { allow(service).to receive(:fetch).and_return("cached") }

  it "uses a stub" do
    expect(service.fetch).to eq("cached")
  end

  it "requires a message" do
    expect(service).to receive(:save).and_return(true)
    expect(service.save).to be_true
  end
end
```

`allow(target).to receive(:method)` replaces calls on that target and returns
`nil` unless configured with `and_return(value)`. `expect(target).to receive`
also requires at least one call, verified after teardown hooks. Calls accept
any arguments, which are evaluated normally. The most recently registered
stub or expectation handles the call. Stubs disappear after every example,
even after failures; the target's original methods are never modified.
Negative receive expectations, argument constraints, and call-count modifiers
are outside this basic API.

Run `fola spec --coverage` to print a sorted line coverage report after the
results, including on failing runs. Tracking starts before spec files load and
includes specs and source files loaded through `require`/`load`. Every line
containing an AST expression is registered, including uncalled method bodies
and untaken branches; blank lines, comments, and closing `end` lines do not
count. Each line reports its number of evaluated AST nodes (multiple events
can occur during a single visit), followed by total covered lines and a
percentage. This measures line coverage, not branch coverage. Coverage is
opt-in and does not change pass/fail status.
