# 0057. Heavy background work starts only when the machine has room for it

- Status: accepted
- Date: 2026-11-17

## Context and problem

Leaving Otos open made the machine un-quiet: it filled the disk. On the 16 GB test Mac, a
read-only ten-minute tour of the installed app (f398d5dc,
machine quiet at the start) was sampled every 30 s from outside: the kernel's pressure level
went from 1 (normal, 61 % available) at launch to 2 (warning, 29 %) within 30 s and stayed at
2 for the ten minutes, load 13–45. The app's own footprint peaked at 367 MB. The pressure is
what Otos's background work drives in other processes and in the file cache
(`docs/research/2026-11-17-background-load-attribution.md`):

| Owner | What it runs | Concurrency | Memory it causes elsewhere | CPU | What bounded it |
| --- | --- | --- | --- | --- | --- |
| Enrichment's downloads (hashing cloud originals) | the provider's download, then a whole read | up to 4 per root, 2 GB in flight, 2 large videos (one large video since 2026-11-28, ADR 0009), a file over 1 GB alone | the file cache: 13.0 GB downloaded and read in 609 s (470 files), served by the provider's process | SHA-1 in Otos, the provider's process | per-root cap, byte budget, free-space floor |
| Descriptions | one request to the system language model's service | one at a time, continuous (143 in 609 s) | that service: about 411 MB at rest, 857–925 MB while describing | model service 10–59 % | none beyond one at a time |
| Text reading | one helper process (`Otos --read-text`) | one at a time, kept alive between pages | the helper: 35–132 MB, each cold start compiling the text model (3–116 s) | the helper | one helper |
| Renders, faces, embeddings | in Otos | the decode budget, enrichment's caps | in Otos's own footprint | 1.3 cores median in a new 2,000-photo library | decode budget, LoadAdmission |
| People, duplicates, search index builds | in Otos | one at a time | in Otos's footprint | in Otos | LoadAdmission |

No background owner asked whether the machine had room: only the window's targets were
judged, and they passed.

### MECE Decision Scope

This ADR owns whether heavy background work may start now, from which facts, and how owners
wait for it. It defers how many units of each kind run at once to each owner (ADR 0009
enrichment and materialization, ADR 0027 the free-space floor, ADR 0048 text reading, ADR 0053
descriptions, ADR 0055 heavy loads), owner state across suspensions to ADR 0032, and the
instruments to ADR 0015.

## Decision drivers

- The machine's conditions, as the platform reports them, decide; time never stands in for
  them (ADR 0033).
- What the person waits on is never held.
- One owner per question: the room answers only "may any start now"; each owner keeps its
  own caps.
- Free memory is for the work: Otos's own footprint is never a reason to hold it.
- What runs is stopped only where it stops safely.

## Considered options

Whether heavy background work asks the machine:

### One `BackgroundRoom` decides per kind of work whether a new unit may start (chosen)

- Good: every owner asks before a unit, and a waiter starts in the step that delivers the
  conditions that open its kind; the window's own work is never held.
- Bad: the enrichment backlog drains only while the machine has room; rows hashed per minute
  are lower on a loaded machine.
- Failure modes: on a machine that sits at `warning`, the backlog waits.

### No owner asks; only the window's targets are judged

- Good: the backlog drains as fast as each owner's caps allow.
- Bad: no background owner asked whether the machine had room (Context).
- Failure modes: a read-only tour took the kernel to warning within 30 s, where it stayed for
  ten minutes.

### A throttle by time (a pause between units, a nightly window)

- Good: simple to build.
- Bad: time stands in for facts the platform reports (ADR 0033).
- Failure modes: it slows the backlog on an idle machine too.

### Moving every cap into the room

- Good: one place holds every limit.
- Bad: per-root fairness, the decode budget's bytes and the one-at-a-time load turn are each
  their owner's single answer; a second copy in the room would be two owners of one question.
  The room answers only "may any start now".
- Failure modes: two owners of one cap disagree.

Where the memory-pressure level is read:

### The kernel's level at each decision, read again on a 5 s poll while work is held (chosen)

- Good: the hold begins at the first decision after the kernel reaches warning, whatever the
  source says, and ends at most 5 s after the kernel lowered it.
- Bad: a poll runs while work is held.
- Failure modes: none recorded beyond the up to 5 s late resume.

### The dispatch source as the level

- Good: the platform's push notification, with no read.
- Bad: it reports late or never (Decision, "The two memory-pressure sources").
- Failure modes: the room believed `normal` while the kernel said warning for minutes.

### Leaving a silent return to normal to the next event

- Good: no poll.
- Bad: the kernel sends no normal to a process it never warned.
- Failure modes: held work would wait for an unrelated change (a thermal or active-app
  report) that may not come in the session.

### Polling the level all the time

- Good: the level always current.
- Bad: a rise is caught by the next decision's read, so a poll while the level is normal
  finds nothing a decision would not.
- Failure modes: none beyond the wasted reads.

When descriptions run:

### While Otos is frontmost and at memory-pressure warning; held only at critical (chosen)

- Good: descriptions are written on a library whose window is in front.
- Bad: their own pressure can keep the machine at `warning` while they run, holding
  background downloads, text pages and heavy loads.
- Failure modes: none recorded; the pressure description writing raises is accepted and
  reported as the descriptions' (ADR 0015).

### Descriptions only while Otos is not the active app (this ADR's first decision)

- Good: the model's memory never competes with the person's own use of Otos.
- Bad: rejected on 2026-11-18 (decision 8).
- Failure modes: on a library whose window is in front, nothing was written.

### A setting for running descriptions in the foreground

- Good: the person decides.
- Bad: the direction is the behaviour, not a choice for the person to make.
- Failure modes: none recorded.

What is held, and what is stopped:

### Hold new background downloads, text pages and heavy loads; let renders and work in flight go on (chosen)

- Good: the visible tiles never wait; nothing in flight is torn down where it cannot stop
  safely.
- Bad: a download in flight goes on whatever Otos holds.
- Failure modes: none recorded.

### Cancelling in-flight downloads at `critical`

- Good: it would free the file cache sooner.
- Bad: Otos holds no handle on the provider's download.
- Failure modes: cancelling only stops Otos waiting for it.

### Holding renders and the in-process walks (faces, embeddings)

- Good: less work at once in Otos.
- Bad: they are in Otos's own footprint, bounded by the decode budget (peak 486–609 MB
  measured on new libraries), and the visible tiles depend on them; the sandbox tour of a
  new 2,000-photo library kept the machine at normal with them running.
- Failure modes: visible tiles wait for the room.

How many text-reading helpers run:

### One helper, never more (chosen)

- Good: one copy of the text model.
- Bad: text pages read one at a time.
- Failure modes: a cold start costs 3–116 s of compile.

### More than one text-reading helper

- Good: more pages read at once.
- Bad: each is a process with its own model.
- Failure modes: none measured; one never waited on another.

## Decision

1. **One owner, `BackgroundRoom`, holds the machine's conditions** (`MachineConditions`):
   the kernel's memory-pressure level, `ProcessInfo.thermalState` and Low Power Mode. Whether
   Otos is the active app is not a condition (decision 8). `MachineConditionsMonitor`, owned by the app delegate, is the one
   listener to the platform's reports; each changes its one field in the step it arrives,
   on the thread it arrives on. The monitor is `nonisolated`: the memory-pressure source runs
   its handler on a global queue, and a handler formed in a main-actor type inherits the main
   actor and traps at entry on the first report (ADR 0032, rule 5).
   **Memory pressure is read at the moment of each decision, not heard** (below, "The two
   memory-pressure sources"): every `hold(for:)` and `untilOpen(for:)` reads
   `kern.memorystatus_vm_pressure_level` first (`MemoryPressureReader`), so a unit never
   starts on a level older than its own question; `LoadAdmission` asks at each request and
   release. The memory-pressure source (`DispatchSource.makeMemoryPressureSource`) is only a
   doorbell: on a report the room reads the kernel, and the kernel's level wins; when the
   kernel cannot be read, the report is the level. **Reopening waits on the kernel's level
   read normal.** When the source reported the rise, the kernel owes this process the return
   to normal (it sends it to every process it warned), so the room waits for that report and
   does not look. Otherwise — the rise found by the room's own read, as in every change of
   the a934ef17 tours (`source=none`) — it reads the level again every 5 s while, and only
   while, the level it holds is above normal (`time: poll`), since nothing reports a return to
   normal to a process the kernel did not tell of the warning; the interval is the kernel's
   own smoothing of a falling level (5 s), so a closer look finds no newer fact. The source's
   claim ends when the level held is normal again. No timer stands in for any other fact
   (ADR 0033).
2. **The room decides, per kind of work, whether a new unit may start**
   (`MachineConditions.hold(for:)`). Four kinds (`BackgroundWork`): a background download of a
   cloud original, a page of text reading, a description request, and a background heavy
   load. Memory at `critical`, a `serious` or `critical` thermal state, and Low Power Mode hold
   every kind. Memory at `warning` holds every kind but a description (decision 8).
3. **Every owner asks before a unit.** The description writer takes a load turn for each
   request (ADR 0055), which waits while the room holds descriptions; the search index waits there before each page of text; the text
   reader asks before each reading. The materializer reads `hold(for: .download)` in its
   admission pass for background requests only and is rung by `observe(_:)`; `LoadAdmission`
   performs `room(_:)` with each kind's hold on every change and, while a load's kind is held,
   grants it only if the current view needs it; a description request waits in it as
   `BackgroundLoad.description`, held as `.description`. A waiter starts in the step that delivers the conditions that open its kind,
   exactly once (ADR 0032 rule 8). An owner waiting names the hold in its status (`heldBy`
   in `op=owners.status` / `op=owners.pending`), and every change logs
   `op=background.room phase=changed` with each kind's hold.
4. **What the person waits on is never held**: an interactive, command or device download,
   a load for the current view, a load the person waits on (`LoadWaiter.user`, which includes a People pass covering the person's own People act, ADR 0055), a render
   the person waits on, and every window read.
5. **What runs is stopped only where it stops safely.** A text-reading helper is let go at
   once when the room holds text reading and no reading runs in it, and mid-reading at
   `critical`; its reading stays owed. A download in flight is not stopped: the provider's
   download goes on whatever Otos holds (`MaterializationCoordinator.cancelWaiter`). A
   description request in flight (about 4 s) and a heavy load in flight finish, whatever the
   level becomes (ADR 0032 rule 3).
6. **Concurrency per kind, from the measurements.**
   - Text reading: one helper, never more. Only one ever ran (the survey's "three readers"
     counted readers seen so far, not alive); each holds its own copy of the text model,
     and its cold start alone costs 3–116 s of compile.
   - Descriptions: one request at a time, as before; the model service answers one at a time.
   - Downloads: unchanged — four per root (2026-10-31), 2 GB in flight,
     two large videos, and a file larger than half the budget alone, so never two multi-GB
     transfers at once. The room adds the hold, not a smaller cap: no measurement shows a
     cap below four costs less per byte hashed.
   - Heavy loads: one at a time (ADR 0055), a description request among them; the load the
     current view needs starts beside a running request.
7. **A reopen starts one load, and not the one that raised the pressure; a heavy load that
   raised it starts only into the room it took.** The held loads resume one at a time (ADR
   0055's single turn). A level read normal is not room enough for a heavy load that costs
   more than the margin above the warning line: `LoadAdmission` admits a heavy load that
   raised the pressure against the share it was seen to take above that line (ADR 0055,
   decision 8), and it waits behind the others. The room keeps the kernel's available share
   from each read and, while a load waits for its requirement (`wantHeadroom(atLeast:)`, told
   after every admission step), reads it on the same 5 s look (`time: poll`: nothing reports a
   rise), telling its observers in the step of the read that reaches it. On a934ef17 every
   reopen restarted a description and a People pass together, and the machine went back to
   warning 3.7–5.6 s later, four times (`docs/research/2026-11-17-launch-pressure-dips.md`).
   Text reading (one helper, 80–169 MB) and downloads (the file cache) reopen in the same step:
   neither was the cost measured.
8. **Descriptions run while Otos is frontmost and at memory-pressure warning** (2026-11-18):
   the OS swaps running apps out. The memory a request takes is the system language model's service's, which macOS
   compresses and swaps out like any other app's; free memory and the app being in the
   background are not preconditions for it. With descriptions held while Otos was active and
   admitted only at 67 % available, none was written on the test Mac (755 owed). A description is
   held only at `critical`, a `serious` or `critical` thermal state, and Low Power Mode, and
   never at `warning`: held there, a request loaded the model, raised the level to warning,
   was held, and started again at the return to normal, 13 dips in 128 s before #943. A
   request in flight is never stopped by a level change (decision 5). The pressure
   description writing raises is accepted: the scorecard reports it as the descriptions'
   (ADR 0015), not as a failure.
9. **Free memory is for the work; Otos's own size is not a condition** (2026-11-18): when
   the computer has resources, they do the work that needs doing. Work is held only by the machine's conditions above, never by how large Otos's
   own footprint has grown: a peak that the machine has room for costs nothing, and holding
   work to keep it small only makes the backlog take longer. The scorecard reports the
   footprint as a number and judges the pressure Otos causes (`machine.pressureCaused`,
   `docs/scorecard-targets.json`). On the tour of ed9454c2 with a camera card attached, the
   footprint peaked at 1,317 MB for a few seconds while its RAWs were developed beside a
   People pass, a duplicates build and description writing, and was 332 MB at the end; the
   heavy loads that waited, waited only for the kernel's warning (32 % available) to end.
10. **Descriptions wait while RAWs are converted** (2026-12-23): a conversion is asked for by the
   person, and its develop and the system language model share the GPU. Over 73 conversions of
   an import, descriptions ran 604 of 664 s; a full-size develop beside them took 6.3 s at the
   median, against 4.5 s for the six with next to none beside them. `RawVersionCoordinator` tells
   the room (`MachineConditions.convertsRAWs`) from the first RAW it works on to the last, not RAW
   by RAW: a request started between two would run beside the next. Nothing is lost: descriptions
   are owed and go on in the step that ends the conversions. Holding them only while a develop
   runs was rejected for that gap, and lowering their priority because the framework offers none.
   The cost: they also wait while a RAW is brought back from the cloud.

### The two memory-pressure sources

Measured on the test Mac (installed f398d5dc, pid 10258, ten minutes): the kernel's
level, read from outside every 30 s, was 2 (warning) from 30 s after launch to the end,
while the app's dispatch source reported warning at 119 s, normal at 271 s and warning at
534 s. In a sandbox tour the kernel read 2 for about 34 s and the source reported nothing
(`docs/research/2026-11-17-background-load-attribution.md`). The two are different facts:

- **`kern.memorystatus_vm_pressure_level` is the kernel's current level.** XNU
  (`bsd/kern/kern_memorystatus_notify.c`) defines it read-only (`CTLFLAG_RD`) and returns the
  internal level converted to the memory-pressure notes: normal →
  `NOTE_MEMORYSTATUS_PRESSURE_NORMAL` (1), warning and urgent → `_WARN` (2), critical →
  `_CRITICAL` (4) (`bsd/sys/event_private.h`), the same bits the SDK's
  `DISPATCH_MEMORYPRESSURE_NORMAL`/`_WARN`/`_CRITICAL` define. The handler's privilege check
  (`PRIV_VM_PRESSURE`) is compiled only for targets other than macOS; on macOS 27 an
  unsandboxed user process reads it with no entitlement (read here: `1`, beside
  `kern.memorystatus_level` 76). It is one `sysctlbyname` call.
- **The dispatch source is a notification the kernel sends to processes it chooses.** The
  SDK documents it as monitoring "changes in memory pressure condition"
  (`dispatch/source.h`). In XNU, `memorystatus_update_vm_pressure()` notifies one candidate
  at a time (`vm_pressure_select_optimal_candidate_to_notify`): a process already notified
  at that level is skipped, one under 10 MB is skipped, the foreground and background passes
  are separate, the least important and then the largest goes first, with 0.25 s between
  notifications and resting periods of 25 s; and a return to normal goes only to a process
  that was notified of warning or critical. So a process may hear a warning late or never,
  and a process never told of the warning never hears the return to normal.
- **No other supported call gives the current level.** `os_proc_available_memory` is
  unavailable on macOS (`os/proc.h`), `ProcessInfo` has no level, `host_statistics64` gives
  page counts, not the level, and `memorystatus_get_level` is not in the SDK.

So the level is read where it is needed, and the source rings the room to read it. Whether
the source ever delivers a normal after a warning it never sent was not measured live
(producing pressure on the test Mac is not safe); the kernel's code says it does not,
which is why the held level is read again on a poll rather than left to the next event.

## Consequences

- Under `warning`, no new text page, background download or background heavy load starts;
  the window's own work and description requests do. Under `critical`, no description starts
  either. The hold begins at the first decision after the
  kernel reaches warning, whatever the source says. When the level returns to `normal`, each
  held owner resumes in the step that reads it: the source's report when it announced the
  rise, else the next look, at most 5 s after the kernel lowered it; held loads resume one at
  a time.
- `op=system.pressure` is the kernel's level over the session: `phase=launch` is the
  room's first read, each read whose level differs from the last logged is `phase=changed`
  (`cause` = `decision`, `sourceReport` or `recheck`, with the source's last report), and each
  source report is `phase=sourceReport` beside the kernel's level. The scorecard's MACHINE
  section reads the launch and changed lines, so a level the source never announced is in it.
- The enrichment backlog drains only while the machine has room: on a machine that sits at
  `warning`, it waits. Descriptions are written at `warning` and while Otos is in front, and
  their own pressure can keep the machine at `warning` while they run, holding background
  downloads, text pages and heavy loads until it reads normal again. Rows hashed per minute
  are lower on a loaded machine.
- A test scripts the conditions (`BackgroundRoom(conditions:)`, `deliver(_:)`), and the
  kernel and its looks (`BackgroundRoom(memory:)` with a scripted `MemoryPressureReader`);
  owners made alone get a roomy room with no reader, so every existing owner test runs as
  before. Only the app's room reads the live kernel.

## Confirmation

- ENR-033 (background work waits for the machine's room) is validated by
  `OtosTests/BackgroundRoomTests.swift`, `OtosTests/MachineConditionsMonitorTests.swift`,
  `OtosTests/LoadAdmissionTests.swift`, `OtosTests/MaterializationCoordinatorTests.swift` and
  `OtosTests/PhotoDescriptionTests.swift`.
- The room's look carries `time: poll`, checked by `script/time-guard.sh` (ADR 0033).
- The scorecard's MACHINE section reads `op=system.pressure` and judges
  `machine.pressureCaused` against `docs/scorecard-targets.json`.
- Review rule: no owner holds work by Otos's own footprint (decision 9).

## Retirement proof

Retired only by a superseding ADR with tours that show background work no longer drives the
machine to warning without the room (for example owners whose costs in other processes are
bounded by the owners themselves), or a platform report of available memory that replaces
the kernel read and its poll.

## Reversal plan

Drop `BackgroundRoom`, `MachineConditions`, `MachineConditionsMonitor` and every owner's
`hold(for:)` ask; `LoadAdmission` then admits by its own turn alone (ADR 0055). One change to
the owners and their tests; ENR-033 is retired, and the tour in Context says what returns.
