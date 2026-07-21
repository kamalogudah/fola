# Contributing to Fola

Everyone is welcome to contribute to Fola!

We are building a kind of Ruby implementation, following as closely as possible to what Matz's
Ruby Interpreter (MRI) does. Where this is not possible, we do the best we can.

When contributing to Fola, make sure that the changes you make are in line with the project
direction. If you are not sure about this, open an issue first so we can discuss it.

## Code Formatting

- Use `zig fmt` to automatically format Zig files.

## Tests

- We prefer specs be brought over from [ruby/spec](https://github.com/ruby/spec) so we are sure
  to match MRI's behavior.
- As we are working to get a spec passing, we inevitably will need to disable certain
  parts of the spec that aren't yet passing. We prefer to use the `FOLAFIXME` helper to do this,
  which is [documented here](TODO).
  (We usually don't comment out failing tests.)
- If existing Ruby specs are not enough to fully define a feature, we try to make adjustments
  to ruby/spec and upstream the changes with a pull request to that project.
- As a last resort, or during certain difficult bootstrapping processes, we sometimes add
  custom tests to the `tests/` directory, especially if such tests are specific to a Fola
  feature or quirk.

## Code submission policy

- Split your changes into separate, atomic commits (i.e. A commit per feature or fix, where the
  tests all pass).
- Wrap your commit messages at 72 characters (even the subject).
- Write the commit message subject line in the imperative mood, starting with a capital letter
  ("Fix Array#first", not "fixed Array#first" and not just "Array#first").
- Write your commit messages in proper English, with care and punctuation.
- Squash your commits when making revisions after a PR review.
- Check the spelling of your code, comments and commit messages.
