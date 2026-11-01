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

This implements issue #145. `expect(actual).to eq(expected)` supplies the
acceptance example's equality check. The broader matcher API, mocks, coverage,
assertions, and benchmarks belong to the remaining testing-framework work.
