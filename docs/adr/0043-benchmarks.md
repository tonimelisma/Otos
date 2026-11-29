# 0043. Performance is measured once a week, in one run with one verdict

- Status: accepted
- Date: 2026-11-18

## Context and problem

Otos has two performance instruments. The **tour** (ADR 0015) runs the installed app over
the reference library and reports what a session felt, against the targets in
`docs/scorecard-targets.json`. The **benchmarks** count the instructions owner code retires
on a generated catalog, per commit. Until 2026-11-18 they ran as two processes. The
benchmarks ran daily, and a flagged case became the next work unless it was accepted.
Every performance PR toured the reference library before and after. Nothing scheduled a tour.

The same outcome was looked for twice, and one short process run rarely is enough
(2026-11-18). The record (`docs/research/2026-11-18-performance-process.md`):

- The tours found every felt win of the performance program (a view from 48.8 s to 51 ms,
  launch from 4.0 s to 1.1 s). The benchmarks found none of them.
- The benchmarks' flags were not felt. Each one took a bisection, a research note and a fix.
  The last was a SQL comment holding `§` and an order walk, measured in a `-Onone` build.
- Chromium, Firefox and rustc all triage a lab counter's alert: they do not block on it, and
  most alerts are not work. They set priorities from user-felt numbers. A one-maintainer project
  has no sheriff, so making every alert someone's next work is the toil this repo had.

Two measured facts shape the counts (2026-11-01, a duplicates build on a copy of the
reference catalog):

- **Wall time is not a stable measure on this machine.** The same build's phases varied
  2–5× between runs while another worktree's `xcodebuild` ran. Parallel checks are normal
  here.
- **Instructions retired are stable.** On the same runs, each phase's count varied by about
  1%.

## Decision drivers

- Priorities come from user-felt numbers: the tour found every felt win, the counts none.
- A one-maintainer project has no sheriff, so an alert must not become someone's next work.
- Measured, not guessed: instructions retired are stable on this machine, wall time is not.
- A PR's verification stays one `script/check.sh`; a tour costs minutes of a quiet machine.
- A felt miss keeps a per-commit trail for finding the commit behind it.

## Considered options

### One weekly run: the tour judges, the counts are the trail (chosen)

- Good: one run, one verdict from user-felt numbers; the counts still give a per-commit trail
  for finding the commit behind a felt miss; a PR costs no measurement.
- Bad: a felt regression is found only within a week, as a range of commits; a rise the
  maintainer does not take up stays.
- Failure modes: a tour that judged nothing or a comparison that failed is `error`, moves no
  baseline and is due again the next day; a miss the weekly tour saw beside other load may not
  reproduce, and is then recorded as `notReproduced=`.

### Keep only the tour

- Good: it measures what the user feels, and it found every felt win of the program.
- Bad: a felt miss would have no per-commit trail.
- Failure modes: bisecting by tour costs about ten minutes a step on a quiet machine.

### Keep only the counts

- Good: a stable per-commit count of Otos's own code.
- Bad: they missed every felt win of the program. They measure a `-Onone` build on a
  generated catalog, so the user's waits, cold reads and memory pressure never reach them.
- Failure modes: flags that are not felt, each taking a bisection, a research note and a fix.

### XCTest `measure` with Xcode baselines

- Good: built into Xcode.
- Bad: one number per machine, pass/fail, no history per commit, and XCTest beside a Swift
  Testing suite.
- Failure modes: a regression has no commit trail to bisect.

### ordo-one/package-benchmark

- Good: an existing benchmarking harness.
- Bad: it runs over a Swift package's code; Otos's owner code is reached through an Xcode test
  target. Adopting it means restructuring the build or a third-party dependency.
- Failure modes: none the ADR records beyond that restructuring.

### Wall-time budgets in `check.sh`

- Good: every check would catch a regression.
- Bad: a budget measured under parallel load either fails on load or is so loose it catches
  nothing (ADR 0033).
- Failure modes: checks that fail when another worktree's `xcodebuild` runs, or catch nothing.

### A results file committed to the tree

- Good: results visible in the tree.
- Bad: every run would be a commit and conflict across worktrees.
- Failure modes: merge conflicts in the results file between worktrees.

## Decision

### One weekly run

- **One entry point, `script/perf.sh`.** `status` prints one line, `op=perf.status
  verdict=due|running|pass|fail|error`, which `script/check.sh` prints on every run. `run`
  does the run. `self-test` holds the status and verdict rules against stubbed inputs, in
  check's fast gates.
- **Once a week.** A run is due when the last one finished seven or more days ago and
  `origin/main` has moved since. A run that could not measure (`error`) is due again the next
  day. Rejected: daily, since the counts' flags were not felt and a felt regression a week old
  is still cheap to find; before every install, which in practice is daily.
- **The session starts it.** The session whose check prints `verdict=due` starts
  `script/perf.sh run` in the background and keeps working. The run re-executes from the
  primary checkout, which outlives the session's worktree. It holds a kernel lock
  (`otos_hold_lock`) on a file in the clone's git directory, so a second start reports
  `phase=skipped` and `status` reads `verdict=running`. The lock dies with the run.
  Rejected: a launchd agent, which is persistent configuration on the test Mac and owns a
  run nobody watches; GitHub Actions, whose `xcode-27` runner is a virtual Mac
  (`VirtualMac2,1`) that reads zero instructions retired (`proc_pid_rusage`, run
  45870604355, 2026-11-26), so it has nothing to count.
- **What it measures, in order.**
  1. **The tour** of the installed app on the reference library, read-only: a launch tour
     with a 120 s idle (`script/scorecard.sh --tour --idle 120`). Two minutes were
     set on 2026-11-18; stall lines are still judged as a rate per 10 minutes. The tour never runs beside a running
     installed app. The run quits that app through the helper `script/install.sh` uses
     (`otos_quit_installed_app`, `script/lib/installed-app.sh`): never while an import or
     reorganization is in flight (then `phase=pending`, and it stays due), with a
     normal Quit, never a kill. It reopens the app in the background when the tour ends,
     however the run ends. The scorecard is saved under the primary checkout's
     `build/scorecards/`.
  2. **The counts** of `origin/main`'s head against the last run's head
     (`refs/bench/baseline`), through `script/bench.sh compare <baseline> <head>`, which
     measures either side that has no records.
- **One verdict.** The verdict is `fail` when any scorecard row is `FAIL`: a target missed
  on the reference library, a tour step that reached its deadline, or memory pressure Otos
  caused. Otherwise it is `pass`. The line names the missed targets (`felt=`) and the flagged
  cases (`cpu=`). A tour that judged nothing, or a comparison that failed or was refused, is
  `error`, and it moves no baseline.
- **What a failure means.** A `fail` is fixed next. The fix starts with one tour that
  reproduces the miss. A miss that does not reproduce is recorded with `script/perf.sh not-reproduced
  <the tour's scorecard>` and left to the next weekly run, because the weekly tour runs beside
  whatever else the machine is doing. The verdict stays `fail` and carries `notReproduced=`,
  so no other session repeats the tour. A
  target changes only by a deliberate decision, in `docs/scorecard-targets.json`.
- **Instruction rises decide nothing.** They are listed in the verdict, and the baseline
  moves to each run's head. The maintainer decides whether a rise is work. The counts remain the
  per-commit trail for finding the commit behind a felt miss (`bench.sh history`,
  `bench.sh compare`). Rejected: a flag that is the next work until accepted, which was the
  process before; its flags were not felt, and it turned every alert into a bisection.
- **Per PR, nothing.** One `script/check.sh` is a PR's verification. A performance PR adds a
  deterministic twin test for its win (rows visited per row returned, stall lines in
  `StallReproductionTests`, a hosted footprint) and says it is measured in the next weekly run.
  No session runs a tour or a comparison for a PR unless it is reproducing a `fail` or the
  maintainer asks for it. Rejected: a before-and-after tour of the reference library on every performance PR, which
  cost about ten minutes of a quiet machine each, often several times a PR.

### The counts

- **The cases live in the test target.** `OtosTests/BenchmarkTests.swift` holds them and
  `OtosTests/BenchmarkSupport.swift` the harness, with the same `@testable` access as any
  test, so a case measures the real owner code.
- **A case counts Otos's own code.** Work that is Apple's (Core Image's crop, Core ML's
  predictions, Vision's text reading) has no case: no Otos change moves its count, and its
  noise is the framework's (up to 45% between processes for the crop). Those suites test
  their results. A new hot path of Otos's own gets a case when it is worked on.
- **They are opt-in.** The suite is enabled only when `OTOS_BENCHMARK=1`, which
  `script/bench.sh` passes through the scheme. `script/check.sh` never measures them, but
  every check runs each scenario that holds a store, a projection or the grid once, small and
  unmeasured (`BenchmarkScenarioTests`, `BenchmarkRun.checked`). What a scenario expects
  beyond its numbers then fails the change that breaks it, not the next weekly run, which
  records nothing for a failed case.
- **Fixtures are generated from a fixed seed, never the reference library.**
  `BenchmarkLibrary` builds about 15,000 stills shaped like the reference catalog of
  2026-11-01, so every commit measures the same catalog. Each case checks that it did its
  work, so a broken fixture fails instead of measuring nothing. No case asserts a budget.
- **A measurement is several test processes, each with one hash seed.** Each side builds
  once in a detached checkout of its commit and runs the suite in `OTOS_BENCH_PROCESSES`
  fresh processes (default 3), each with `SWIFT_DETERMINISTIC_HASHING=1`. Each case gets one
  warm-up run and five measured runs.
  - For each run the harness records the instructions the test process retired
    (`proc_pid_rusage`, `ri_instructions`) and the wall time. A process's result keeps the
    median instructions, their spread, and the median and minimum milliseconds.
  - Counting is process-wide, because a case's work hops between actors and into the
    frameworks' threads, and the suite is serialized. A case that asks what the main thread
    alone spends (the `….mainThread` grid cases) counts that thread's own instructions
    (`thread_selfcounts`).
  - Several processes, because a count differs from one process to the next by more than its
    samples vary inside one: the allocator (xzone malloc) and the frameworks' worker threads
    settle differently in each process, and neither can be held still on a release macOS.
  - One hash seed, because random seeding alone made some cases differ by 4–5% between
    processes; with one seed, under 2% (`docs/research/2026-11-11-benchmark-process-variance.md`).
- **Results are recorded per commit, as git notes** (`refs/notes/benchmarks`), one JSON
  object per case and process, with the machine model, macOS, Xcode, configuration and
  harness number. Notes attach data to the exact commit measured, are shared by every
  worktree of the clone, and survive branch removal. An append is built on a ref of its own
  and moves the shared ref only if it is unchanged, so a parallel append is never lost.
  `compare` sets only records of one harness and machine against each other.
- **When a case is flagged.** Its median over head's processes rose by more than 2% and by
  more than the case's noise, the widest range its processes spanned on one commit over the
  newest 10 measured commits. The rise is also beyond every process's range: head's lowest
  sample still exceeds base's highest. A smaller or noisier rise is reported as
  `within noise`.

## Consequences

- A week costs one run in the background of one session: a tour of about eleven minutes with
  the installed app quit for that time, and for each side without records a build and three
  test processes (about five minutes). A PR costs no measurement.
- A felt regression is found within a week, as a range of commits. An instruction rise is
  shown once in the weekly line and always in `bench.sh history`. A rise the maintainer does not
  take up stays, and drift below the per-run noise is not flagged run to run.
- Acts are timed only in a sandbox library (ADR 0015), so the weekly run does not judge
  `act.resultMs`. Their CPU paths have cases (`grid.choiceReconfigure…`, `grid.hideApply…`),
  and the sandbox tour measures them when the maintainer asks or an act is being fixed.
- The counts build at `-Onone`, which the installed app does not run (ADR 0030).
- Numbers compare only on one machine and configuration. Notes stay in the local clone
  unless pushed (`git push origin refs/notes/benchmarks`).

## Confirmation

- `script/perf.sh self-test` holds the status and verdict rules against stubbed inputs. It runs
  in `script/check.sh`'s fast gates and in CI (`.github/workflows/ci.yml`).
- `script/check.sh` prints the `op=perf.status` line on every run, so a due run is seen.
- `OtosTests/BenchmarkScenarioTests.swift` runs each scenario that holds a store, a projection
  or the grid once, small and unmeasured (`BenchmarkRun.checked`), on every check, so a change
  that breaks what a scenario expects fails its own check. Each case in
  `OtosTests/BenchmarkTests.swift` checks that it did its work.
- Review rule: a PR adds no tour, comparison or wall-time budget to its own verification, and a
  performance PR adds a deterministic twin test for its win.

## Retirement proof

A superseding ADR that shows either a lab counter that finds felt misses the tour does not, or
a way to measure felt performance per commit at a PR's cost, with the misses of past weekly
verdicts reproduced by it.

## Reversal plan

Change the due rule in `script/perf.sh` and its self-test (for example, back to daily), or
make flagged counts block again in its verdict. The cases, the harness and the notes
(`refs/notes/benchmarks`) stay as they are; nothing in the catalog or the app changes.
