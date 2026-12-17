# Lessons

Rules learned the hard way that are not obvious from the code, and problems still open. When an
open problem is solved, or a rule moves into a test, an ADR or CLAUDE.md, its entry is deleted
here.

## Rules learned

- SQLite (3.54) never plans an index as covering for a query that reads a generated column,
  even a stored one that is a key column of that index: a read testing `best_kind` loads each
  row it seeks. Adding columns to make such a read covering buys nothing; check the plan with
  `EXPLAIN QUERY PLAN` first (`docs/research/2026-12-06-shutter-press-stacks.md`).
- A long SwiftUI modifier chain type-checks in seconds, on one core of every build that
  compiles it: `ContentView.body` took 12.6 s until it was split into a view property and two
  `ViewModifier`s. Find such code with `-Xfrontend -warn-long-function-bodies=200
  -Xfrontend -warn-long-expression-type-checking=200`
  (`docs/research/2026-12-05-ci-build-time.md`).
- A cache that is restored, added to and saved again grows forever: Build Cache's compilation
  store reached 3.1 GB and slowed every shard's compile, not only its restore. Build a saved
  cache from empty.
- Core Image decodes HLG to display light, BT.2100's OOTF applied (HLG 0.38 → 0.129, 0.75 →
  1.00, 1.0 → 4.93 over reference white): a gain in scene light, as the camera look's, is the
  gain to the power 1.2 in the light the sliders act on (ADR 0076).
- Where a tone stage sits in the slider chain changes what a fit can reach: Highlights after the
  tone curve darkened highlights the curve had already compressed, 10.7 ΔE_ITP from the camera
  look on a high-contrast clip, 4.7 once it moved before Exposure
  (`docs/research/2026-12-01-camera-video-auto.md`).
- A long check is watched, never awaited: a verify run once hung for 9 h 40 m and nothing
  reported it. `script/check.sh` prints a heartbeat and detects a stalled test host itself
  (`long-checks` skill).
- Green checks do not prove what a user sees: on 2026-11-19 every check passed while half of
  All Media's tiles were blank. Every full-tier CI run captures each view, and the final report
  says what each capture showed (`dod` skill).
- A test that passes alone can fail under load. Two such failures were reproduced only by
  running a test 150 times in parallel inside the full suite
  (`docs/research/2026-11-15-two-load-only-test-failures.md`); "flake" is never a root cause.
- Reading CI right after a push or a description edit can read the previous, green `CI gate`
  while the new run is still queued: wait until no run on the head commit is unfinished first
  (`script/stage pre-merge`).
- A cloud session's proxy refuses GraphQL, tag pushes and branch deletion: use REST (`gh api`)
  and leave branch deletion to GitHub's delete-on-merge and the Branch cleanup workflow.
- AVFoundation's async reader is not asynchronous inside: `AVAssetReader.outputProvider(for:)`'s
  `next()` waits in `copyNextSampleBuffer` on the calling thread. A pass over a whole video
  run on the cooperative pool holds one of its threads throughout; on CI's three-core runner,
  parallel passes held them all and the suite hung (PR 14). Run such a loop under
  `withTaskExecutorPreference` on a queue of its own, as `DolbyVisionExport` does.
- The same holds for every platform call that blocks its thread for long: an Image I/O HEIF
  encode (it waits inside VideoToolbox), a Vision request, a Core Image fit. A `@concurrent`
  function leaves its caller's actor but still runs on the cooperative pool, which has one
  thread per core. On CI's three-core runner, two edit saves' encodes and an Auto read held all
  three while 19 ready tasks waited, and the shard hung (issue #47). Such work runs under
  `withTaskExecutorPreference` on a queue of its own (`RenderedEditImages.staging`,
  `VideoAutoAdjustment.read`), and logs the queue it ran on.
- `perFrameHDRDisplayMetadataPolicy = .generate` attaches Dolby Vision metadata only to frames
  AVFoundation's own compositor draws; a custom compositor's frames carry none. Generate the
  metadata from a second pass over the encoded video (ADR 0069).
- An FSEvents stream started "since now" misses a write made right after it is armed:
  `fseventsd` resolves "now" when it registers the stream, later than the call returns. Under
  file churn, 5 to 8 writes in 150 went unreported, and a watch waiting for one waited forever
  (issue #6). Start every stream from an event id (`FSEventsGetCurrentEventId()` or a stored
  one), with `FullHistory`, as `CatalogFilesystemWatcher` and `OriginalPathWatch` do.
- An `AVAssetWriter` fed input by input by hand deadlocks once its video encoder holds frames
  back to reorder them: the video input never becomes ready again (40 to 75 frames into a
  moving picture with sound, at any lead of the sound). A test fixture marks its inputs
  `expectsMediaDataInRealTime`; production writes one input (`VideoEncoder`).
- A test host cannot read `~/Downloads` (macOS asks for consent nobody can give from `xctest`):
  `AVAsset.load` there waits forever. Copy real media into the worktree's ignored `logs/` first.
- A `CIImageProcessorKernel` that only encodes Metal into Core Image's command buffer sets
  `synchronizeInputs` to false: by default Core Image waits on the CPU for every input first,
  which doubled the cost of rendering Auto's 17 small candidates with Highlights and Shadows
  (`docs/research/2026-11-30-local-contrast-stage.md`).
- Core Image takes two kernels compiled from one Metal source for one another: once a context has
  drawn the first, it draws the second with the first's code when their inputs have the same
  shape (macOS 27.2; seen in Vivid's Curve and Color Mixer, and in the HDR look's kernels on
  like inputs, though no photo was drawn wrong). Every kernel has a source of its own:
  `MetalKernel.compiled(from:)` refuses any other, and the lint `kernel_has_its_own_source`
  keeps callers on it.
- A thumbnail, preview or face-frame encode called from the cooperative pool goes through
  `ThumbnailStore.offThePool`; every stage logs the queue it held
  (`op=thumbnail.stage phase=finished queue=`), and one on the pool logs a fault
  (`phase=onCooperativePool`). Tests too: their own encodes on the pool deadlocked a shard
  after the production callers were fixed (PR 60's CI). Enrichment, Immich sync and face-frame encodes
  on the pool, beside blocked tests, held every thread of a 3-core runner while VideoToolbox's
  work for them waited for one. Tests that block run their work on an owner's own queue (a
  render lane, `LiveEditRenderer`'s) or run `.serialized`: a queue made per call is a thread per
  concurrent test (`docs/research/2026-11-25-ci-runner-cooperative-pool-deadlock.md`).
- Moving every test that blocked on the pool to `offThePool` once did not keep new ones off it:
  two later tests read Apple's Auto and opened a RAW from their own bodies, and with the Open
  With menu's LaunchServices query, held by its test, they held all three pool threads of a
  runner (PR 85's CI). Each blocking wait now reports itself on the pool (`CooperativePool`,
  `op=… phase=onCooperativePool`): Apple's Auto, the RAW support wait and the encodes; the Open
  With build runs on a queue of its own. A test that runs one of them reads them through
  `offThePool`.
- A test that waits on a condition with no deadline turns a missing behavior into a hang, not a
  failure: with Auto-by-default adoption taken out, `DefaultAutoTests`' pane test parked in
  `waitUntil` and `check.sh` reported `DEADLOCKED` after seven minutes. When proving a test red,
  run the tests that wait separately from the ones that assert, so the assertions' red output is
  read before the stall detector kills the host.
- `script/requirements-authority-check.sh` finds a tagged test's body by counting braces, and a
  brace inside a string counts: a raw-string JSON fixture in a tagged test's body ended the body
  early ("no failing assertion"). Keep such fixtures in a helper outside the body.

- MediaMetadata: measure a parse's read pattern on real files before tuning I/O: on a 991-file
  corpus HEIF made 138 reads for 1,533 bytes inside one 100 KB region, and TIFF 21 reads for
  1,155 bytes inside 44 KB. That is why the reader buffers internally and reports both read
  counts.
- MediaMetadata: don't verify a preview's bytes before reporting it: over MTP it cost two extra
  round trips per RAW file, about 130 s across a 991-item card, to prove what the decode proves
  free.
- MediaMetadata: don't follow a RAW's SubIFD to classify it: real ARWs keep it just past the
  first 128 KB, so following it costs a transport round trip per file. IFD0 evidence is enough.
- MediaMetadata: don't require a preview's declared dimensions: Sony's ARW omits them in exactly
  the directories that carry previews. Order previews by byte length.
- MediaMetadata: keep the extraction revision per family: a single global number made every JPEG
  look stale for a HEIF fix, and for a cloud library a re-read is a download.

## Open problems

- Suites that have failed only sometimes, repeated every week by the Repeat A Suite workflow:
  `StallReproductionTests`, `RemovableVolumeMonitorLiveDiskImageTests`,
  `MediaOperationCoordinatorTests`, `CatalogProjectionShownFirstTests`, `EditedVideoExportTests`
  (a 4:2:2 export once decoded 5 of 30 RPUs on a loaded shard, [issue #43](https://github.com/tonimelisma/Otos/issues/43)),
  `DevelopCensusTests` (it compared the process-wide develop count with one read earlier,
  which another suite's develop had raised; it now asserts only its own develop), `DefaultAutoTests`
  (one of 70 readings of its RAW fitted other sliders, Exposure 0.17 for 0.19, from the same Apple's
  Auto; the two `op=edit.auto` lines differ first in the fit's second stage, 0.60 for 0.59, so one
  small render of the fit came back different, and why is unknown). A suite leaves the list
  once its cause is fixed and a weekly repeat has passed since.
- The rest of the blank-slate architecture review (the fix-table recount, Duplicates waiting
  behind People, an HEVC frame-seek failure seen only on real files) is tracked in
  [issue #51](https://github.com/tonimelisma/Otos/issues/51).
