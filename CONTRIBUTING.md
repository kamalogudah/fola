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

## Test coverage

- `zig build coverage` runs the runtime and standard library tests under
  [kcov](https://github.com/SimonKagstrom/kcov) (install it first, e.g.
  `brew install kcov` or `apt install kcov`) and prints line coverage for
  every file in `src/vm/`. It writes an HTML report to
  `zig-out/coverage/merged/kcov-merged/index.html` and a summary to
  `summary.md` beside it.
- The step fails when the standard library as a whole, or any one standard
  library module, is below 90% (`-Dcoverage-threshold=N` changes the
  floor). Modules whose untested code can only run on another host
  (`js.zig`, `wasi.zig`, `icu.zig`; see `HOST_DEPENDENT` in
  `scripts/coverage_report.py`) are exempt from the per-module floor.
- Zig compiles only the functions some test references, so code no test
  calls at all doesn't count against coverage: test a new function
  directly, not just through the code that will eventually use it.

## Documentation

- Every public declaration in `src/vm/` needs a `///` doc comment, and
  every file a `//!` module comment.
- Every builtin method a class answers must be documented on its page in
  `docs/stdlib/` (or the subsystem guide in `docs/`). When you add a
  method enum to `src/vm/eval.zig`, map it to its page in
  `scripts/check_docs.py`.
- `zig build check-docs` (run by `zig build test`) enforces both.

## Changelog

- Every change that users can notice (a new method, a behavior change, a
  bug fix, a removal, a security fix) adds an entry to the
  `## [Unreleased]` section of [CHANGELOG.md](CHANGELOG.md) in the same
  commit or PR. Put it under the matching heading: `Added`, `Changed`,
  `Deprecated`, `Removed`, `Fixed`, or `Security`
  ([Keep a Changelog](https://keepachangelog.com/en/1.1.0/)).
- Describe the change from the user's side and reference the PR or issue
  number where there is one, e.g. `` `Array#tally` (#206) ``.
- CI fails a pull request that doesn't touch `CHANGELOG.md`. For changes
  with nothing to tell users (CI, refactors, typo fixes), add the
  `skip-changelog` label to the PR.

## Releases

1. Rename `## [Unreleased]` to `## [X.Y.Z] - YYYY-MM-DD`, add a fresh
   empty `## [Unreleased]` above it, and update the compare links at the
   bottom of `CHANGELOG.md`.
2. Set `.version` in `build.zig.zon` to `X.Y.Z`.
3. Merge to `main`, then tag it: `git tag -a X.Y.Z -m "vX.Y.Z"` and
   `git push origin X.Y.Z`. The release workflow publishes a GitHub
   release named `vX.Y.Z` whose notes are that version's changelog
   section.

## Code submission policy

- Split your changes into separate, atomic commits (i.e. A commit per feature or fix, where the
  tests all pass).
- Wrap your commit messages at 72 characters (even the subject).
- Write the commit message subject line in the imperative mood, starting with a capital letter
  ("Fix Array#first", not "fixed Array#first" and not just "Array#first").
- Write your commit messages in proper English, with care and punctuation.
- Squash your commits when making revisions after a PR review.
- Check the spelling of your code, comments and commit messages.
