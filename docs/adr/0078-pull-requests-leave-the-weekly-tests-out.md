# 0078. Pull requests leave the weekly tests out, and the suite is cut to what earns its place

- Status: accepted
- Date: 2026-12-05

## Context and problem

A Swift change's CI took 10 min 42 s even after the cache fix (#75) and the type-checking fix
(#76). That is past ADR 0044's budget. Each of the three shards builds the whole test module,
101k lines that recompile whenever OtosKit's interface changes, and then runs its third of
2,571 tests (`docs/research/2026-12-05-ci-build-time.md`).

A read of every test sorted them into four groups:
- about 70 duplicate another named test, or check a log line, a message string or the platform;
- about 375 are variations of one behavior that one parameterized test covers;
- about 135 are heavy tests that need not run on every change: benchmarks, memory and stall
  harnesses, live and scale tests, frozen per-migration data tests, extra random-walk seeds and
  video-encode edge cases;
- the rest each check something no other test does.

## Decision drivers

- A Swift change verified within ADR 0044's budget.
- No requirement loses its last test, and every test still runs somewhere.
- No second test target, scheme or harness to maintain.

## Considered options

### A second test target for the weekly tests

- Good: the weekly tests are out of the pull request's build by construction.
- Bad: a second target, scheme entry and set of build settings; helpers shared with the main
  suite would need a third module or duplication.
- Failure modes: a helper moved to the wrong target breaks one of the two builds.

### A compilation condition (chosen)

- Good: one switch. A weekly file sits inside `#if !OTOS_SKIP_WEEKLY_TESTS`, and a build with
  `OTOS_SKIP_WEEKLY_TESTS=1` parses it without type-checking or running it. Helpers stay where
  they are.
- Bad: a weekly file can stop compiling unnoticed until the next weekly run or Mac build.
- Failure modes: a pull request's build and Build Cache's could differ in the switch, which
  would make every compile job a cache miss. Both set it, in `ci.yml` and `cache.yml`.

### Only skipping the heavy tests at run time (`.enabled(if:)`)

- Good: no build change.
- Bad: they still compile on every pull request; several already work this way and cost
  compile time every run.

## Decision

- **The weekly tests leave the pull request.** Weekly tests are wrapped in
  `#if !OTOS_SKIP_WEEKLY_TESTS`. `otos_build_settings` (`script/lib/xcode.sh`) adds the
  condition when `OTOS_SKIP_WEEKLY_TESTS=1`. CI's shards set it for pull requests and pushes,
  and Build Cache sets it so the jobs it saves are the ones a pull request replays. The
  scheduled and dispatched CI runs, `bench.sh`, `perf.sh` and every local Mac build compile and
  run them.
- **The suite is cut in the same change.** Duplicates are deleted, and variations of one
  behavior are merged into parameterized tests. A merged test keeps every requirement ID its
  sources carried.

## Consequences

- A pull request compiles and runs about 1,990 tests instead of 2,571, and about a fifth less
  test code.
- A new heavy test (a benchmark, a memory or scale measurement, a live server, a random walk
  beyond one seed) goes inside the condition.
- A weekly test broken by a change shows up in the Tuesday CI run, or in a Mac session's build,
  rather than in the pull request.

## Confirmation

- `CI gate` on pull requests runs the cut suite.
- The scheduled CI run builds without the condition and runs everything, weekly tests included.
- `script/process-check` still finds a `Validates:` test for every requirement.

## Retirement proof

Runners fast enough that the whole suite fits ADR 0044's budget on every pull request.

## Reversal plan

Remove the condition from `ci.yml`, `cache.yml` and `script/lib/xcode.sh`. The weekly files then
compile everywhere. Undoing the cut means restoring the deleted tests from history.
