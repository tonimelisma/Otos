# The 3-core runner's pool deadlocked again (2026-12-06)

## Question

PR 85's shard 2 of `Build And Test (Xcode 27)` ended `check: DEADLOCKED` after 250 tests, on a
runner with three cores (`op=check.host cpus=3`). PR 85 changes one SwiftUI view. What held the
shard, and why did the fix of 2026-11-25 not keep it from happening again?

## Evidence

The hang report's sample (`check-…-sample.log`, in the job's `check-logs` artifact) shows three
threads of the cooperative pool, all three blocked for every sample:

| pool thread | test | blocked in |
| --- | --- | --- |
| 1 | `AutoAdjustmentTests/aDarkStillIsFittedToApplesAuto` | `AppleAuto.init(reading:)` → `CIImage.autoAdjustmentFilters` → Vision's face detection, `dispatchGroupWait` |
| 2 | `EditRenderingTests/exposureIsInStopsToFiveEitherWay` | `ImageRenderer.openRAW` → `fetchResources`, the semaphore wait for Core Image's report |
| 3 | `CatalogWindowViewModelOpenWithTests/staleMenuBuildIsDiscarded` | the Open With build's LaunchServices query, held by the test's gate until the test releases it |

The concurrency dump taken with it lists 1,264 tasks enqueued and waiting for a pool thread,
the gate's releasing test among them. A fourth wait, `SearchReadingTests`' scene labels, ran on
a test queue of its own (`offThePool`) and was blocked in Vision's `dispatchGroupWait` too. The
three idle workqueue threads ran nothing. The same tests passed on PR 83's run: the deadlock
needs all three pool threads held at once.

## Why it came back

The fix of 2026-11-25 (`docs/research/2026-11-25-ci-runner-cooperative-pool-deadlock.md`) moved
every test that called Vision or the RAW support wait from its own body to `offThePool`. Two tests
written later call them from their bodies again: nothing reports a blocking wait on the pool
except an encode (`op=thumbnail.stage phase=onCooperativePool`). And production's Open With
build queried LaunchServices from a `@concurrent` function, on the pool, which its test models
by holding the query.

## Change

- `CooperativePool.reportIfOnPool` logs a fault naming the queue for a blocking wait found on
  the pool: the encodes (as before), Apple's Auto (`op=auto.apple`) and the RAW support wait
  (`op=render.rawResources`).
- Each Open With build runs on a queue of its own (`net.melisma.Otos.openWith`), so a query
  LaunchServices is slow to answer never holds a newer build.
- The two tests read Apple's Auto and open their RAWs through `offThePool`.
- A first run of the 19 suites that reach these waits, with the reports in, logged one more on
  the pool: `RAWResourcesTests/aFailedDownloadThrowsItsDomainAndCode`, whose report comes at
  once, so it could not hang. It goes through `offThePool` too.

Not done here: a check that fails a run on any such fault, rather than logging it
(issue #86).

## Sources

- GitHub Actions run 47770097605, job 146464409850 (shard 2/3), its log and `check-logs`
  artifact (`op=check.hang`, the sample and the concurrency dump).
- `docs/research/2026-11-25-ci-runner-cooperative-pool-deadlock.md`.
- ADR 0032, rule 6.
