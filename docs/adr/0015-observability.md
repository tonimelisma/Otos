# 0015. Observability (Unified Logging + Instruments)

- Status: accepted
- Date: 2026-07-09

## Context and problem

Otos had three overlapping diagnostic sinks: `OtosLog`/signposts,
a bespoke `CatalogDiagnostics` JSONL actor, and `GridTelemetry` scalar counters
flushed to JSONL. No human reads logs; the agent consumes unified logging, and
Instruments consumes interval signposts. The extra sinks had no consumer and
added actor-hop latency plus maintenance cost.

## Decision drivers

- No human reads logs: the agent consumes unified logging, and Instruments consumes interval
  signposts. A sink without a consumer is cost.
- A diagnostic contract must be findable in a capture taken after the fact.
- No actor hops or hot-path work for diagnostics nobody reads.
- Performance is judged on what the user feels, on the reference library, not on CPU counts
  alone.

## Considered options

### One facade (`OtosLog`), one sink (unified logging), plus interval signposts (chosen)

- Good: one place to read every line; `.notice` and above persist; Instruments sees exactly
  the intervals a template inspects.
- Bad: `.debug` (and, in practice, `.info`) does not persist without a logging profile, so a
  contract signal must be logged at `.notice` or above; the unified log keeps only about 1,017
  characters of a message.
- Failure modes: a busy session's lines rotate out of the log's store before `log show` reads
  them, so a tour is read from a live capture and labelled `PARTIAL` when it dropped lines.

### Bespoke JSONL sinks (`CatalogDiagnostics`)

- Good: a file the app controls.
- Bad: no consumer; unified logging already persists `.notice`+.
- Failure modes: actor-hop latency and maintenance cost for lines nobody reads.

### Bare event signposts (`emitEvent`)

- Good: a point marker on an Instruments timeline.
- Bad: no Instruments workflow points at them; a log line serves instead.
- Failure modes: annotations that accumulate without a question they answer.

### Scalar counter snapshot machinery (`GridTelemetry`)

- Good: cheap aggregate counters.
- Bad: one unread JSONL row; hot-path counters without a reader.
- Failure modes: hot-path cost with no reader.

### MetricKit hang diagnostics for stall attribution

- Good: system-collected hang reports.
- Bad: delivered to the app later in a payload, not beside the stall's own log line; the agent
  reads logs as the stall happens.
- Failure modes: a stall that cannot be tied to the session's lines.

### Time Profiler as the only way to name a stalled frame

- Good: full stacks with symbols.
- Bad: a stall at launch, or one that happens once a day, is over before a trace can be
  attached.
- Failure modes: the stalls that matter most go unnamed.

### A periodic memory sampler

- Good: a footprint curve over time.
- Bad: the kernel keeps the lifetime peak footprint, and the events a user feels already
  checkpoint it.
- Failure modes: timer work that wakes the process for numbers the kernel already holds.

### The benchmarks as the measure of a performance fix

- Good: deterministic instruction counts.
- Bad: they count CPU work on a generated catalog; the waits, cold reads and memory the user
  feels never reach them.
- Failure modes: a fix that passes the benchmarks and changes nothing the user feels.

## Decision

**One facade (`OtosLog`), one sink (unified logging), plus interval signposts
solely as Instruments annotations.**

### Logging

- Levels: `.error`/`.fault` for failures and stalls (always persisted);
  `.notice` for operation boundaries the agent greps after a run; `.info`/
  `.debug` for detail available only live, during `log stream`. **macOS does not
  persist `.debug` (or, in practice, `.info`) for a subsystem without an explicit
  logging configuration profile** — confirmed 2026-08-03 by capturing a live
  session and finding zero `.debug` messages retrievable via
  `log show --info --debug`, even though `log show` requests both levels. A
  signal named in `docs/requirements.md` as a diagnostic contract — anything the
  agent must be able to find in a capture taken after the fact — is therefore
  emitted at `.notice` or above; `.debug` is only for chatter the agent accepts
  losing (per-frame/per-asset volume) and is willing to read solely via a live
  `log stream` session. The app bundle now carries that profile
  (`OSLogPreferences` in `Config/Otos-Info.plist`, ADR 0030), so `.info`/`.debug`
  from the app process persist; the rule above still holds because the unhosted
  test process (`xctest`) carries no profile.
- Structured `op=`/`phase=` boundary lines go exclusively through
  `Logger.noticeOperation`/`errorOperation`/`debugOperation`
  (`OtosKit/Support/Instrumentation.swift`) — never a hand-rolled
  `.debug("op=…")`/`.info("op=…")` string. A SwiftLint custom rule
  (`structured_log_via_helper`) makes the accidental form a build error, so the
  log level of a structured line is always a deliberate choice.
- Everything is `privacy: .public` — the agent must read paths and scalars;
  this is an unsandboxed local tool on the user's machine.
- Structured convention: messages start with a stable `op=` token, then
  `key=value` pairs (e.g. `op=catalog.library.ensure phase=finish rootPath=…`).

### Signposts

Interval signposts remain only for operations an Instruments template inspects
(structural apply, zoom, scan enumerate/write/flush/reconcile, enrichment
batch write, store queries, window publication/state build/apply, filesystem
event batch). A new signpost must name the Instruments question it answers.
Bare event signposts (`emitEvent`) are rejected — no Instruments workflow
consumes them; use a log line instead.

### Agent workflows

- `script/logs.sh stream [Category]` — live capture.
- `script/logs.sh show --last <duration> [Category]` — post-hoc ndjson.
- `script/profile.sh "<Template>" <duration>` — `xctrace record`.
- `script/profile-export.sh <trace>` — `xctrace export` wrapper.
- `script/stall-stacks.sh --last <duration>` — each main-thread stall with the stacks
  sampled while it lasted, parts joined and Swift symbols demangled.
- `script/survey.sh` — one session's whole-machine picture from outside the app, without
  root: a Time Profiler trace attached to the pid, footprint and memory by region at each
  moment, disk, CPU and energy counters for Otos and every readable process, the
  neighbours' memory, folder sizes before and after, network bytes, and one
  summary.md/summary.json holding names, counts and sizes only
  (`docs/research/2026-11-16-broad-survey-static.md`).

### The performance loop's instruments

Performance is judged on what the user feels, on the reference library. The
weekly run (ADR 0043) owns when it is measured and what a miss means. These instruments are
what the run's tour and a diagnosis read. The benchmarks' instruction counts cannot see a
read waiting for a connection, a cold disk read, memory pressure, owners waking each other
or a real backlog, and these can:

- **Resource checkpoints** (`ResourceCheckpoint`, `OtosKit/Support/ProcessResources.swift`).
  At events, never on a timer — session start, window attached, catalog open, first grid,
  search index loaded, each People build, each scope intent and its paint, each store stall, each tour
  step and the system's memory-pressure report (`DispatchSource.makeMemoryPressureSource`,
  the platform reporting the fact) — one serial utility queue writes `op=process.memory`
  (`phys_footprint` from `TASK_VM_INFO`, its kernel-kept lifetime peak
  `ri_lifetime_max_phys_footprint`, resident size, SQLite's heap, the system's free,
  compressed and swapped memory), `op=process.usage` (CPU time, disk bytes read and
  written, and page-ins `ri_pageins`: faults served from disk, `proc_pid_rusage`) and, where the caller reaches the Store, `op=catalog.store.use`:
  every transaction's time by connection role and Store operation, and the change
  notifications by kind of fact, since launch, with `op=catalog.store.reads` beside it: the
  catalog page bytes each role and its heaviest operations read into SQLite's cache
  (`SQLITE_DBSTATUS_CACHE_MISS`, reset as each transaction ends, times the page size). Every
  transaction is accounted to an operation: a write to the function that asked for it
  through the Store's one writer (`CatalogWriter`), a read to its lane's caller, the open's
  work to `catalogOpen` and a new connection's own statements to `connectionOpen`;
  `BackgroundOwnersIdleTests` fails on any left `unnamed`. With the `op=contentHash` lines,
  which carry the bytes of each original read whole and the owner that read it, and the
  page-ins, the scorecard splits a session's disk read by owner (`DISK READ BY OWNER`) and
  names the rest not attributed: originals read for metadata and renders, previews decoded
  for faces, descriptions and search, and frameworks. The kernel keeps the peak, so no periodic
  sampler exists. A store stall's holders leave on `op=catalog.store.stall.holders` parts
  beside its line, so the line keeps its waiter and wait; a named write that waited 100 ms
  for the writer logs `op=catalog.store.writeWait`; the order read splits its SQL
  (`orderSqlMs`) from making the window's IDs (`mapMs`).
- **The machine's level and Otos's process tree.** `op=system.pressure` is the kernel's
  memory-pressure level as the background room reads it (ADR 0057):
  `phase=launch` is its first read (`kern.memorystatus_vm_pressure_level` as `level` and
  `systemLevel`, `kern.memorystatus_level`, the share it counts available, the thermal state
  and Low Power Mode); `phase=changed` is each later read whose level differs from the last
  logged, with its `cause` (`decision`, `sourceReport`, `recheck`) and the pressure
  source's last report (`source`), so a level the source never announced is logged; and
  `phase=sourceReport` is each report of the pressure source beside the kernel's level. Each text-reading helper logs what it cost so far after each
  page and as its session ends (`op=process.usage phase=helper role=textReader`: its CPU and
  peak footprint from `proc_pid_rusage`, cumulative, so a helper alive at the app's quit is
  still counted); the scorecard keeps each helper's last line. The scorecard prints the level over the
  session (`MACHINE`: the level at launch, each change, seconds at each level) and the
  process tree's CPU and footprints, and judges `machine.pressureCaused`: from a launch at
  `normal`, a level that left `normal` came while Otos was the new workload (FAIL), except
  the seconds description writing accounts for, which is accepted because the OS
  swaps running apps out (ADR 0057 decision 8): an episode above normal whose memory hold began
  with a description request running (`op=load.admission phase=memoryHold held=true
  running=description`) is the descriptions' whole, and in any other episode the seconds a
  request ran (its `phase=granted` time plus its `phase=released` `ms`) are; a session whose
  every second above normal is theirs is `ACCEPTED`, with its value the seconds left over (0);
  from any other launch level the machine was not quiet and the row is `NOT-JUDGED`. The log
  cannot say whether another workload started after Otos, so a FAIL is Otos's on a machine
  kept otherwise quiet. `script/survey.sh`'s summary prints the same from its live capture,
  and counts the text readers alive at each moment apart from those seen so far. The system
  language model's service and the indexing daemons run as other users, so only the
  survey's `top` columns see them.
- **The tour** (`SmokeTour`, debug builds, which the installed app is). `OTOS_TOUR=1` makes
  a session walk the sidebar, scroll, open four neighbouring stills the loupe can show
  without a download (an original on this Mac, or a stored preview), step through them,
  compare two, show Info, search, filter by a kind the scope's published options offer,
  sort and sit idle, each through the gesture's own intent and each waiting on the fact
  the app reports (a paint, the visible thumbnails, the loupe's image, a query's state),
  then put the window back and quit. A tour writes no preference: its session's domain is
  session-only (ADR 0020), so a tour ended at any point leaves the user's saved place and
  zoom as they were. A scroll ends when every visible tile shows what the
  catalog holds for it now (its detail read, and its thumbnail decoded or none rendered
  yet), on a report whose visible set holds the step's target; the report counts the
  tiles with no thumbnail yet (`withoutThumbnail`), so a render backlog is a number, not a
  deadline. Those scrolls jump, and show one screenful in one commit; the continuous
  scroll that follows them moves the grid down 12,000 points at 1,500 points a second,
  frame by frame on the window's display link, as a trackpad scrolls it
  (`ScrollHitchProbe`), and reports the frames the display delivered late
  (`op=ui.scrollHitches`: `hitchMs`, `hitchMsPerSecond`, `worstFrameMs`), judged against
  Apple's hitch-time ratio (`scroll.hitchMsPerSecond`,
  `docs/research/2026-11-18-tour-scroll-hitches.md`). A window not on screen presents no
  frames, so its scroll is printed `OCCLUDED` and judged by nothing. A tour's loupe and Compare never download an original:
  their requester refuses every download for the session (`PaneOriginalDownloads.never`,
  `ReadOnlyOriginals`), so a cloud-only photo shows its stored preview and nothing more.
  The act steps (Like, Dislike, Not Rated, Move to Trash then Undo, then five of each in a row, each issued once the one before shows its result) run only in a sandbox
  home (`CFFIXED_USER_HOME`, not the account's home) whose every source lies inside it on a
  volume mounted inside it, and are skipped elsewhere with the reason (`notSandboxHome`,
  `sourceOutsideSandbox`, `trashOutsideSandbox`). The volume is what keeps a tour's files out
  of the account's Trash: `FileManager.trashItem` moves an item into its own volume's Trash,
  which on the boot volume is the account's `~/.Trash` whatever `HOME` says
  (`docs/research/2026-11-16-trash-destination-by-volume.md`). So a tour trashes through the
  same system Trash a user's Move to Trash uses, on a sandbox library
  (`script/sandbox-library.sh`, `script/scorecard.sh --seed <photos>`): a sparse APFS image
  mounted inside the sandbox home holding generated photos (words, skies, near-duplicates,
  GPS, anniversaries) and two short videos, either camera-size photos in one folder or, for
  a library of the reference size (`--seed 160000 --seed-media small`), 64 × 64 JPEGs of a few
  KB in a year / month / ten-day folder tree with the features a small share of it, so the
  costs that grow with the library (the window's apply and grid edit, the projection's
  re-read, the Store's write) are met at the reference size without a real library taking an act;
  registered by the app itself through the
  window's Add Library intent (`OTOS_SANDBOX_LIBRARY`, `SandboxLibrary`, ADR 0020). After
  every tour in it the account's Trash is tested by path for each generated file; one found
  there is removed and the run fails, and the run's end detaches the volume (never forced)
  and removes the home, which takes a cut-short tour's trashed files with it. Rejected: a
  tour-only Trash folder injected into `MediaTrashCoordinator.FileOperations`, which would
  time a move the user's Move to Trash never makes. Each act is timed from its intent to its
  result committed on the grid on the main actor, `op=ui.actToResult phase=finish` (the grid
  rendering the act's tile with the choice, now or when it is next laid out; handing the
  collection view an order without the trashed items; or, for Undo's Put Back, with them
  again), in every session, toured or not. That commit sets the tile's views and layers, or
  the collection view's order, whether or not the window server composites the window, so a
  covered window or one on a sleeping display measures the same fact a lit one does. The
  finish line says whether the window could present it (`window=visible|occluded|noWindow`),
  and in a visible window the first display-link callback after the commit is reported apart
  as the frame that presented it (`phase=presented`, matched by `report=`); the scorecard
  prints `occluded` for that number when nothing presented it, and holds only the commit to
  the 100 ms target. The tour's choice acts act on a tile the collection view holds when the
  first one runs, never one scrolled to: an occluded window lays its views out only about once
  a second, so a scroll there lands short and its photo is not laid out within a step's
  deadline (`docs/research/2026-11-17-act-result-in-an-occluded-window.md`). Each choice act
  is submitted in the main-actor turn that finds its tile held, after every wait before it
  (`SmokeTour.submitWhileHeld`): an apply that lands during a wait, such as enrichment
  reordering the grid as it learns capture dates, can move the tile out of the held set, and
  an act submitted then times the later layout that brings the tile back, not its own result
  (`docs/research/2026-11-19-act-result-behind-a-reorder.md`). Such an act brings the tile
  back on screen first, and its step says how often (`broughtBack=`). Nothing makes a
  tour's window visible on an unattended Mac without changing a user setting or waking the
  display, and the tour does not try. The scorecard reports a Move to Trash's
  and a Put Back's file work apart, matched by batch (`fileWorkDoneMs`). Projection's intents
  are forwarded off the main actor, so an act's hold never waits for a main-thread turn.
  `OTOS_TOUR_ABLATE` leaves named
  background owners unstarted for that session ("what if it were free"); it is read only
  beside the tour flag, every owner starts otherwise (`BackgroundOwners`, tested), and a
  session with any off says so at `.error`.
- **The scorecard** (`script/scorecard.sh`, parser `script/lib/scorecard.py`). Reads one
  session's lines and prints launch, every click to paint with its breakdown, stalls and
  their holders, background passes, memory, who held which resource, the tour's steps and
  the idle window, each number beside its target (`docs/scorecard-targets.json`); a number
  no line carries is listed as not measured, and a tour step that ended at its deadline
  is a FAIL row of its own. Each paint carries what the process paid between its intent's
  checkpoint (`event=paintStart`) and its paint's (`event=paint`), matched by order and
  scope; one with 100 or more page-ins is marked `pagedIn=<n>`, so the machine paging the
  process back in reads apart from a wait of Otos's own. The mark never changes a verdict.
  The tour's restore of its launch scope after the idle window is a `return after idle`
  (`click.returnAfterIdleMs`), reported apart so `click.returnMs` holds warm returns only.
  The memory section says when the peak footprint was reached (between two samples) and
  which tour step had just finished and which was running then.
  `--compare` reads a field an older saved scorecard lacks as unknown. `--tour` runs a tour and saves the scorecard
  under `build/scorecards/`. A tour is read from a live capture of its session, not from the
  log's store, which rotates a busy session's lines out before `log show` reads them (two
  reference-size tours lost their act lines that way). The capture is one `log stream --style
  compact --level info` of the toured executable (no line it reads is logged at debug). It opens before the launch and closes
  once a marker logged after the app's exit has come through. Compact style is used because
  it is the style in which the stream reports what it dropped; the JSON styles drop silently
  (`docs/research/2026-11-17-scorecard-live-capture.md`). The scorecard prints
  `capture=live lines=<n> dropped=<notices> logShowLines=<n> logShowOnly=<n> end=seen|missing complete=yes|no`
  (`logShowOnly`: lines `log show` still held that the capture lacks) and labels a capture
  that dropped lines, lacks one `log show` held, or never saw its end, `PARTIAL`. `log show` is
  read alone only when no capture exists, and then `complete=unknown`. It passes the tour its idle length and step deadline, and
  calls the tour stuck only after a silence longer than the longest of them (and a settled
  tour's settle deadline, and the wait for a sandbox library's first walk,
  `--library-deadline`, 900 s by default) plus a minute, so a long idle is never cut. A tour is one of two
  kinds, and the scorecard says which (`kind=`): a `launch` tour takes its first step at the
  first grid, under the launch's own load (the harsh sequence that found real defects), and
  a `settled` tour (`--settled`, `OTOS_TOUR_START=settled`) first waits for the launch's
  background work to settle as a person's session meets it: the window's
  `launchSettlement` at `launchWork`, every owner caught up to the moment all had started
  (ADR 0032): it covered what it owed then, or works only its own backlog. An owner says itself when all it owes, runs and holds is its
  backlog (`QuiescentOwner.worksBacklog`): enrichment's hashing and downloads of rows off
  screen with the background transfers it hands the materializer, the search index's
  embeddings and readings once its memory is in line with the catalog, the descriptions'
  walk. On a cloud library those last hours, and a person's session meets the window with
  them still walking, so "the launch's own requests are covered" is the stage and "nothing
  is owed anywhere" (`op=owners.quiescent`) is the last one. A tour that registers its own
  library (a sandbox home, `OTOS_SANDBOX_LIBRARY`) is not settled by the launch's stages:
  those were judged on the catalog before the library existed, so they could be met before
  its walk began. It waits instead, from
  the moment that library's first walk is complete, for every owner caught up to that moment
  (`CatalogWindowViewModel.untilOwnersCaughtUp`): the requests the walk's rows raised are
  covered and only the backlogs are still walking (`op=tour phase=settled by=libraryWork
  backlog=<owners>`). The launch reaches its stages
  in turn and logs each with the owners still on a backlog then (`op=owners.settled
  phase=duplicatesBuilt|launchWork backlog=<owners>|none`), and the scorecard prints them
  (`settled: no stage reached` when none was). `duplicatesBuilt` is the duplicates owner's
  own covered request: the build the launch asked for, the first request it takes, has
  succeeded and been published, whatever enrichment's digests ask of it later. Every tour's
  Duplicates step, at launch too, waits on it and the window showing groups, then clicks the
  row, or reports `groups=0` when there is none to click; on a small library enrichment may
  not have hashed anything by then, so the step shows the groups the catalog already holds. It never waits a fixed time; its wait has a deadline (900 s by
  default) and one that reaches it is `settled(deadline)`. `--compare` compares only a
  session of the same kind and prints the mismatch otherwise; a saved scorecard older than
  the kind is a launch tour's. Every tour ends by logging each owner's status, so a session
  whose owners never all settled names them and what each owed, ran or held. `--optimized` with `--dev` first builds the dev app with the
  installed app's compiler settings (ADR 0030) into a DerivedData of its own, so a sandbox
  tour times the code the installed app runs; `--ablation-matrix` tours with every owner off, each alone
  and none off, in one table. It never fails a run and is not part of `script/check.sh`; its
  parser is tested there against synthetic lines. Its `FAIL` rows decide a verdict in one place
  only, the weekly run (ADR 0043).

## Consequences

- Smoke `--verify` asserts `op=catalog.library.ensure` via `log show`, not JSONL.
- Stall detection logs `op=mainThreadStall` at `.fault`, with a `stallID` and the
  number of stack samples taken while it lasted (`stackSamples`). The monitor's tick
  runs only once the main thread is free again, so it cannot see what held the thread.
  `StalledThreadWatcher` can: on a thread of its own, from the second missed beat on
  (150 ms of silence), it samples the main thread's stack every 50 ms by suspending it,
  walking its frame-pointer chain inside its own stack, and resuming it, with nothing
  allocated, locked or logged while it is suspended. The tick then logs the stall's
  distinct stacks, the two most sampled, as `op=mainThreadStall.stack` lines at
  `.notice`. Each frame is `image+0xoffset` with the image's nearest symbol, and each
  stack is split into parts of at most 900 characters, because the unified log keeps
  only about 1,017 characters of a message (measured 2026-11-11).
- Session correlation: `op=sessionStart session=… kind=…` once at launch.
- Store query paths emit `waitMs` (pool acquisition) and `execMs` separately so
  GRDB reader-pool contention is measurable without Instruments; tile-detail
  logs those fields at `.debug` (live-stream only, not durable — see above), and
  slow queries (`queryMs > 50`) also at `.notice` (durable). See
  `docs/research/2026-07-10-grdb-reader-pool-qos.md`.
- Import naming decisions, presentation frames, enrichment-to-plan invalidation,
  and the explicit card-erase path are durable structured diagnostics. Naming
  logs identify wall-clock versus settled filesystem-mtime decisions; presentation
  logs identify the state and byte progress applied to the bar; erase logs report
  actual deleted, skipped, failed, and freed-byte totals rather than planned
  counts.
- A source import session mints one `run=` identifier when planning begins. The
  identifier is carried through plan, readiness, batch, erase, and presentation
  boundaries so a single run can be reconstructed without treating `batch=` as a
  substitute; `script/logs.sh` accepts `--process` because test-host diagnostics
  are emitted by `xctest`, not `Otos`.
- `script/synthetic-card.sh` creates and destroys scoped ExFAT and case-sensitive
  APFS image-backed removable volumes for agent-owned import and erase checks.
  Its measurements and the detach/re-attach procedure live in
  `docs/research/2026-08-21-synthetic-removable-volume.md`.
- The `OtosLog` subsystem is the constant `net.melisma.Otos`, never
  `Bundle.main.bundleIdentifier`. OtosKit is loaded by the app *and* by the
  unhosted test bundle (ADR 0023), whose `Bundle.main` is the `xctest` tool, so
  deriving it filed every test-run log line under `com.apple.dt.xctest.tool`
  where `script/logs.sh`'s subsystem predicate could never match it. The
  subsystem identifies this code, not the process that loaded it. A test run is
  readable with `script/logs.sh show --last <duration> --process xctest`, which
  is how the naming-fact and readiness defects ADR 0026 settles were diagnosed.
- `script/verify.sh` runs every stage to completion and reports which failed. No
  stage may hide another: the static gates once aborted the script under `set -e`
  before the test suite ran, so a formatting nit and five failing tests were
  indistinguishable at the exit code. Guard self-tests print an expected `FAIL:`
  against a seeded bad oracle; that output is suppressed unless the self-test
  itself fails, so every `FAIL:` in a verify log is real.

## Confirmation

- SwiftLint custom rule `structured_log_via_helper` (`.swiftlint.yml`) makes a hand-rolled
  `op=` line a build error.
- `script/check.sh` runs the scorecard parser's tests (`script/lib/scorecard_test.py`) against
  synthetic lines.
- `StallStackTests` and `StallReproductionTests` pin the stall watcher's stacks;
  `ProcessResourcesTests` the resource checkpoints; `BackgroundOwnersIdleTests` fails on any
  Store transaction left `unnamed`; `SmokeTourTests` and `SmokeTourActWindowTests` the tour.
- Review rule: a new signpost names the Instruments question it answers, and a signal named in
  `docs/requirements.md` as a diagnostic contract is logged at `.notice` or above.

## Retirement proof

A consumer other than the agent and Instruments (for example a human reading a log viewer, or
a crash and hang service the agent reads beside the session's lines), or a unified-logging
change that persists `.info`/`.debug` for the unhosted test process, shown in a superseding
ADR.

## Reversal plan

Adding a second sink means a new writer behind `OtosLog` and a reader for it; nothing in the
`op=` convention has to change. Dropping the scorecard or the tour removes `script/scorecard.sh`,
`script/lib/scorecard.py`, `SmokeTour` and their tests, and leaves the weekly run (ADR 0043)
without its measure.
