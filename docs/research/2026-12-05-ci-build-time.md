# Where a Swift change's CI time goes (2026-12-05)

## Question

A pull request that changed OtosKit's interface (#74) took 14 min 50 s from push to `CI gate`,
against ADR 0044's budget of six to nine. Where did the time go, and what removes it?

## Measured on GitHub's `xcode-27` runner (three cores)

#74's run 47485989061. Its three Build And Test shards ran side by side. Every Ubuntu gate
finished within 40 s of the push.

| Step of a shard | Shard 1 | Shard 2 | Shard 3 |
|---|---|---|---|
| Restore the build caches (3,091 MB) | 115 s | 56 s | 109 s |
| Build (`check.sh` heartbeat `stage=building`) | about 8 min | about 9 ½ min | about 7 min |
| Tests (`stage=testing` to the end) | about 3 min | about 1 ½ min | about 2 min |

Xcode's timing summary for each shard: `SwiftCompile (41 tasks) | 806.982 seconds`. Of the
cache's compile jobs, 186 replayed and 34 missed: an OtosKit interface change misses every
OtosKit and OtosTests job, as ADR 0044 expects.

The cache had grown without bound. Build Cache restored the previous store, built into it and
saved it again, so it kept every earlier commit's jobs: 2,820 MB on 2026-12-01, 2,896 MB later
that day, 3,091 MB on 2026-12-05, against 198–710 MB when ADR 0044 measured it.

After Build Cache was changed to build into an empty store (#75), its run on main
(47488252488), a whole cold build, took 240 s to build, with `SwiftCompile (41 tasks) |
497.024 seconds`, and saved 544 MB. The same compile work took 807 task-seconds in a shard
that had restored the 3 GB store, so the large store slowed the compiles themselves, beyond its
restore. A shard now restores 544 MB.

## Type-checking hotspots

A build-for-testing on an M1 Pro (Xcode 27.2, Debug, no compilation cache) with
`-warn-long-function-bodies=200 -warn-long-expression-type-checking=200`:
`SwiftCompile (47 tasks) | 598.803 seconds`, 110 warnings. The largest:

| Declaration | Type-check |
|---|---|
| `ContentView.body` | 12,569 ms |
| an expression in `ContentView.body` (the eject alert's chain) | 2,482 ms |
| `PeopleView.gallery` | 2,214 ms |
| `MediaGridStructureChangeTests.grid` | 917 ms |
| `VideoFaceReader.onePerPerson` | 863 ms |
| `CatalogStoreQueryPlanTests.everyOrderOfAWideScopeWalksItsIndexAndReadsNoTableRow` | 725 ms |

Every other one was under 500 ms. A body type-checks on one core inside its batch's job, so
`ContentView.body` alone held one of the runner's three cores for longer than 12 s on every
build that compiled it.

## Conclusion

- The compilation cache is rebuilt from empty on every push to main (ADR 0062, item 4).
- `ContentView.body`, `PeopleView.gallery` and `VideoFaceReader.onePerPerson` are split so that
  each part type-checks on its own.
- The tests are a third or less of a shard; the build is the rest. Cutting tests saves
  about a minute.

## Sources

- GitHub Actions runs 47485989061 (#74), 47488252488 (Build Cache on main after #75),
  and the caches API's sizes for keys `build-macOS-27B52-*`.
- Swift frontend flags `-warn-long-function-bodies` and `-warn-long-expression-type-checking`
  (Swift compiler's own diagnostics, `swift -frontend -help-hidden`).
