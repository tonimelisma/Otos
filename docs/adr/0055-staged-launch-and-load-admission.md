# 0055. Background owners start after the first grid, and heavy loads take turns

- Status: accepted
- Date: 2026-11-16

## Context and problem

Every background owner started the moment the catalog's load returned, beside the window's
first read, and its tasks inherited `.userInitiated` from a task the window model started on
the main actor. Tours on the reference library (installed f192041a,
`docs/research/2026-11-16-performance-baseline.md`) measured:

| Owners running | Launch to first grid | Peak footprint |
| --- | --- | --- |
| none | 2,200 ms | 336 MB |
| the search index alone | 3,608 ms | 973 MB |
| People alone | 1,875 ms | 2,263 MB |
| all of them | 2,760 ms | 3,804 MB |

The heavy loads overlapped: the footprint was 2,191 MB when the search index finished its
load at 17 s while People's pass ran, and People applied at 39.7 s. On a 16 GB Mac with about
100 MB free before Otos starts, two such loads at once push the catalog's pages out of
memory, and every later read is paid from disk.

### MECE Decision Scope

This ADR owns when the window starts its background owners, which of their loads are
admitted one at a time, in what order, and the priority their tasks run at. It defers each
owner's own work and its request counters to its ADR (0009 enrichment, 0042 duplicates, 0046
Immich, 0047 People, 0048 search), owner state across suspensions to ADR 0032, and
publication to ADR 0005.

## Decision drivers

- The first grid is not slowed by background work.
- No two heavy loads overlap: two at once push the catalog's pages out of memory on a 16 GB
  Mac.
- The load the current view needs is never stuck behind another.
- Owners start on a fact the window reports, never on a timer (ADR 0033).
- Decisions in one step per event, with no suspension between a release and the next grant.

## Considered options

When the owners start:

### When the window applies the catalog's first state (`op=launch.firstGrid`) (chosen)

- Good: the first grid paints without the owners' loads beside it.
- Bad: background work starts later after launch.
- Failure modes: none recorded beyond the later start.

### The moment the catalog's load returns, beside the window's first read

- Good: background work starts as early as possible.
- Bad: the tours measured 2,760 ms to the first grid and a 3,804 MB peak with all owners
  running, against 2,200 ms and 336 MB with none (Context).
- Failure modes: the first grid waits for the owners' loads.

### A delay after launch before the owners start

- Good: no signal to wait for.
- Bad: time standing in for a fact the window reports (ADR 0033).
- Failure modes: too short overlaps the first read; too long starts work late.

How heavy loads are admitted:

### One at a time, by `LoadAdmission`, a pure machine behind a lock (chosen)

- Good: the machine decides in the step that delivers each event; the footprint's peak moves
  toward the largest single load's.
- Bad: a People pass or duplicates build asked for while another load runs waits for it.
- Failure modes: a user's People act waits at most one running load longer.

### A doorbell loop for the admission

- Good: the owner-state rules' usual shape (ADR 0032).
- Bad: every caller would hop to it (the window model by a task per query or an extra
  stream, the deinit not at all). The machine decides in the step that delivers each event.
- Failure modes: a release and the next grant would be two steps with a suspension between
  them.

### A cap of more than one heavy load

- Good: more work done at once.
- Bad: two loads at once is the overlap measured above.
- Failure modes: the catalog's pages pushed out of memory.

### Admitting the walks page by page

- Good: the walks would take turns too.
- Bad: each page is bounded already; the memory and the cold reads the tours measured are
  the bounded loads', and a description request's, which is admitted on its own
  (decision 7).
- Failure modes: none recorded; it would admit what is bounded already.

What the view's load waits for:

### The view's load goes first, and starts beside a description (chosen)

- Good: a click on People, Duplicates or a search never waits up to 11 s behind the model.
- Bad: the view's load and a description can run at once; the model's memory is the model
  service's.
- Failure modes: none recorded beyond that overlap.

### Preempting the running load for the view's

- Good: the view's load starts at once.
- Bad: it throws away work already paid for; the longest bounded load waited out is one
  pass.
- Failure modes: a cancelled pass publishes nothing.

How descriptions are admitted:

### A request takes a turn, held only by the room (chosen)

- Good: descriptions run on a Mac that sits at 45–53 % available; the pressure a request
  raises is charged to no load.
- Bad: descriptions per minute fall while People works.
- Failure modes: while descriptions keep the machine at warning, background heavy loads wait
  in the room until it reads normal.

### Re-admitting a load that raised the pressure once the share exceeds the one it was granted at (#941)

- Good: a load held only as long as the pressure lasts.
- Bad: the bar did not cover what a request costs.
- Failure modes: on installed b1429daa, from 45 % available at launch, a description was
  granted at 30–54 % thirteen times and twelve warnings followed one within about 5 s,
  128.4 s at warning in 617 s: each re-admission a few points higher fell back below the
  line.

### A cost floor for descriptions (67 % available) with a per-session ratchet (#941, #943)

- Good: it stopped the dips.
- Bad: the direction of 2026-11-18 replaces it (decision 8).
- Failure modes: it stopped every description on the test Mac, which never reached 67 %.

### Holding descriptions at memory-pressure warning

- Good: no request loads the model at warning.
- Bad: a description is held only at critical (ADR 0057).
- Failure modes: before #943 a request held at warning loaded the model, raised the level,
  was held, and was let start again at the return to normal: 13 dips in 128 s.

### Taking descriptions out of the turn

- Good: descriptions never wait for a heavy load.
- Bad: a background People pass would run beside a cold request again, the overlap of
  decision 7.
- Failure modes: the pressure the request raised would be charged to the People pass
  (decision 8), holding it for the session.

### A size for each load read from the model

- Good: an exact cost instead of a measured one.
- Bad: the model's resident size and whether it is loaded are not readable by a process; the
  line and the costs are what the kernel reported.
- Failure modes: none; it cannot be built.

### Lowering the requirement after a clean run

- Good: a warm request costs a few points.
- Bad: the next one may be cold.
- Failure modes: a requirement that falls re-admits the request into the room it ran out of.

How a load that raised the pressure is ordered:

### It ratchets its requirement and waits behind every other load; the room reopens on one load (chosen)

- Good: the same grant is never repeated into the same room, and each load is seen alone.
- Bad: a heavy load that raised the pressure starts in the background only with the room it
  took, for the session.
- Failure modes: an unread share admits a load: an error is not a fact.

### Only ordering a load that raised the pressure behind the others

- Good: no requirement to keep.
- Bad: with one heavy load, there is nothing to order it behind.
- Failure modes: in a sandbox tour of a library with no faces, People passes took
  milliseconds and the description request was the only heavy load; every reopen re-granted
  it at once and the machine went back to warning within 3–4 s, three times in 40 s
  (`docs/research/2026-11-17-launch-pressure-dips.md`).

### Re-granting the held loads in their old order at a reopen

- Good: no reordering.
- Bad: the load that was running when the level rose starts again first.
- Failure modes: it raises the level again: four dips in one minute on a934ef17.

The owners' priority:

### `.medium`, below the window (chosen)

- Good: below the window and keeps the walks that make visible thumbnails prompt.
- Bad: owners still compete with other apps' work at that priority.
- Failure modes: none recorded.

### `.userInitiated`, inherited from the window model's task

- Good: nothing to set.
- Bad: the owners run at the window's priority, beside its reads.
- Failure modes: background work competes with the first grid.

### `.utility` or lower for the owners

- Good: the owners yield further to everything else.
- Bad: the walks that make visible thumbnails would run late whenever the window is busy;
  `.medium` is below the window and keeps them prompt.
- Failure modes: visible thumbnails arrive late.

## Decision

1. **Owners start after the first grid.** `CatalogWindowViewModel` starts its background owners
   when it applies the first state the catalog's load answers — the moment it logs
   `op=launch.firstGrid` — never on a timer (ADR 0033). They start in one explicit order:
   enrichment and materialization (the visible tiles' thumbnails), the Immich accounts' sync,
   render signatures, preview faces, place names, the search index, descriptions, and the
   metadata re-read.
2. **Heavy loads take turns.** One owner, `LoadAdmission`, admits the bounded loads that hold
   hundreds of megabytes or read much of the catalog, one at a time: a People pass, a
   duplicates build, a build of the search index's vector file from the catalog (ADR 0048;
   opening a current file reads no table and is not admitted), an account's mirror
   pairing, and each request for a photo's description (ADR 0053), whose memory is the
   system language model's (`BackgroundLoad`). An owner wraps such a load in `run(_:_:)`, which waits for its turn and
   releases it when the body returns or throws. None runs before the window opens the
   admission at its first grid. Loads asked for before then run in `BackgroundLoad.launchRank`
   order (People, duplicates, search index, mirror pairing, the derived folder, the first
   description); after it, in the order asked, so a
   load that asks again goes behind those already waiting and never starves them. Readying
   the first search query (`searchPrepare`, ADR 0048) runs last (`runsLast`): behind every other
   waiting load, whenever it asked.
   - **A load the user waits on does not take a turn.** A query's or the intent to search's
     encoder load (`run(_:for: .user)`, `LoadWaiter.user`) is granted at once, before the first
     grid and beside the load running, and no waiting load is granted while it runs. On the
     reference library the first search, typed about 6 s after launch, waited 1,306 ms for an
     encoder load that had itself waited 2.7 s behind six background loads
     (`docs/research/2026-11-16-first-search-after-launch.md`). Rejected: letting the user's
     load take the next turn, which still waits for the load running (a People pass ran 8.9 s
     in that session); and stopping the running load, which ADR 0032 rule 3 forbids.
   - **A People pass that covers the user's own People act is a load they wait on.** A name
     given or removed, a merge, an undo: the act's path asks `PeopleAssignment.requestForUser()`,
     which records the request it made as a revision (`userAwaited`, ADR 0032 rule 2); the
     pass that starts while it is uncovered runs `for: .user`, and a background People pass
     already waiting is promoted to the user's (`LoadAdmission.promote`, machine event
     `.promote`), granted at once. On the reference library a face named Kim left its twin HEIC
     Unidentified for 133 s, the People pass waiting in the room's memory hold (2026-11-19). A
     pass owed only to background facts (faces read, catalog changes) waits its turn as before.
     Rejected: marking the pass from the catalog change the act wrote, which the projection
     forwards with every other change and so cannot tell whose it was; and a boolean a
     finishing pass clears, which an act during the pass would lose.
3. **The view's load goes first.** Every query the window applies says which load its view
   cannot answer without (`BackgroundLoad.needed(by:)`: a search needs the index, People and
   a person need People, Duplicates and a group need the duplicates build), and that load runs
   next. It does not stop the load running: published or unpublished, a heavy load is never
   cancelled for another (ADR 0032 rule 3).
4. **Teardown starts nothing.** The window shuts the admission in its deinit: every waiting
   load hears `CancellationError` and never starts, and no later request is admitted. A
   waiting task that is cancelled withdraws its request at once.
5. **Owners run below the window, and no lower.** Every owner's tasks run at
   `TaskPriority.backgroundOwner` (`.medium`), inherited from the task that starts them; the
   window's state consumption stays `.userInitiated` (ADR 0032 rule 6). No load runs lower: a
   granted load holds the one turn, and macOS throttles `.background` work hardest, its CPU and
   its I/O, page-ins included, while other work runs. A derived-folder look started at
   `.background` was granted the turn in a full check under parallel load and made no progress
   for minutes, holding People, the duplicates build and the search index behind it (the idle
   guard's hang of 2026-11-16). Each grant logs its priority (`op=load.admission phase=granted
   priority=`).
6. **The admission is a pure machine behind a lock.** `LoadAdmissionMachine.handle(_:)` is the
   only writer of its state (ADR 0032's second shape, like `ImportSessionMachine`), held in a
   `Mutex` with the waiters' continuations; a continuation is resumed after the lock is
   released. Opening, wanting and shutting down are synchronous, so the main actor calls them
   in the step that applies the intent, and teardown from a deinit that cannot await.

7. **A description request takes a turn.** On the reference library a cold request made the
   system load its 3B model and image encoder into the model's service while a People pass
   ran; the machine-wide compressor grew 1.5 GB in 3.6 s and the kernel went to
   memory-pressure warning, and each time the background room reopened the two started
   together again and the machine dipped again, four times in a minute
   (`docs/research/2026-11-17-launch-pressure-dips.md`). The writer runs each request inside
   `run(.description)`; a request is bounded (3–11 s), so its turn starves nothing, and the
   walk between requests holds no turn. **The view's load does not wait for a request:** while
   a description holds the turn, the load the current view needs (decision 3) is granted beside
   it in the step it is wanted or asked (`LoadAdmissionMachine.beside`), so a click on People,
   Duplicates or a search never waits up to 11 s behind the model. Its memory is the model
   service's, not Otos's footprint, so this is not the two-loads-at-once overlap rejected under Considered options;
   nothing else is granted until both end.
8. **A heavy load that raised the pressure is admitted against the room it was seen to take;
   a description never waits for headroom.** Descriptions run while the app is in front, and
   the OS swaps running apps out (2026-11-18). The test Mac sat at
   45–53 % available, so the cost floor this decision used to set for descriptions (67 %
   available) held all of them: 0 written, 755 owed on the tour of 6dc46aa3
   (`docs/research/2026-11-16-performance-baseline.md`). The memory a request takes is in the
   system language model's service, which macOS compresses and swaps like any other app's;
   free memory is not a precondition for it.
   - **A description is held only by the room** (ADR 0057: critical memory pressure, a serious
     or critical thermal state, Low Power Mode). It has no requirement, never ratchets, and its
     grant clears the record of the last grant, so pressure that rises while it runs is charged
     to no load. A grant beside it (decision 7) is not measured either: two run at once.
   - **A heavy load's grant that raised the pressure ratchets its requirement.** Loads run one
     at a time, so the background heavy load granted last when the room's memory hold begins
     (ADR 0057) is the one the machine was carrying as the level rose (`op=load.admission
     phase=pressureRaised`). Its requirement (`LoadAdmissionMachine.RoomNeed`) is a share of
     `kern.memorystatus_level`, read by the room: the line at which the test Mac goes to
     warning, 32 % (`BackgroundLoad.warningLinePercent`: across the tours of
     `docs/research/2026-11-17-launch-pressure-dips.md` the kernel read warning at as much as
     31 %, never above, and returned to normal only at 33 % or more), plus its measured cost —
     the share at its grant less the lowest share read from the grant to the hold, the
     warning's read included. It becomes the largest of what it was, the line plus that cost,
     and one point above the share it was granted at, so the same grant is never repeated
     into the same room; it never falls in the session. No load has a requirement until a
     grant of it raised the pressure.
   - A load that raised the pressure also waits behind every other waiting load (before only
     readying a search) for the session; the room reopens on one load, the next at its
     release, so each is seen alone. A hold for any other reason measures nothing, and an
     unread share admits a load: an error is not a fact. Nothing reports a rise in available
     memory, so while a load waits for its requirement the room reads the kernel on its 5 s
     look (ADR 0057); every admission step tells the room the requirement a waiting load needs
     (`Admission`'s `afterStep`).
   - Each beginning and end of the room's memory hold logs the loads running up to it
     (`op=load.admission phase=memoryHold held= running=`), so the scorecard attributes the
     pressure a description raised to descriptions (ADR 0015).

The walks of enrichment, render signatures, preview faces, place names, and the search
index's embedding drain are not admitted; descriptions' walk is not, its requests are. Each holds one bounded page at a time and
runs for as long as its backlog lasts, up to hours: an exclusive turn held for that long would
starve every bounded load behind it.

## Consequences

- Launch to first grid moves toward the 2,200 ms measured with no owner running, and the
  footprint's peak toward the largest single load's, since no two overlap. On the final
  tours of the performance program the first grid painted in 1,052–1,271 ms and the peak was
  327–390 MB (`docs/research/2026-11-16-performance-baseline.md`).
- A People pass or duplicates build asked for while another load runs waits for it; with
  People or Duplicates shown, theirs runs next. A user's People act therefore waits at most
  one running load longer than before.
- `op=load.admission phase=granted` (with `waitMs`) and `phase=released` (with `ms`) log every
  turn, so a tour reads how long each load waited and ran; `phase=pressureRaised` names the
  load that ran into a memory hold.
- A description waits for one running load, at most a People pass; with People passes asked
  continuously, requests alternate with them, so descriptions per minute fall while People
  works. A description starts whatever memory is available, while Otos is frontmost, and at
  warning. While descriptions keep the machine at warning, background heavy loads (a People
  pass after new faces, a duplicates build) wait in the room until it reads normal; the load
  a view needs starts at once, beside a request if one runs. A heavy load that raised the
  pressure starts in the background only with the room it took, for the session.
- A test that makes an owner alone gets an open admission of its own; the window's owners
  share the window's.

## Confirmation

- ARC-065 (staged launch and load admission) is validated by
  `OtosTests/LoadAdmissionTests.swift`, `OtosTests/BackgroundRoomTests.swift`,
  `OtosTests/PeopleStoreTests.swift`, `OtosTests/PeopleViewModelTests.swift`,
  `OtosTests/PhotoSearchIndexTests.swift` and `OtosTests/SearchQueryReaderTests.swift`.
- The room's look carries a `time:` tag, checked by `script/time-guard.sh` (ADR 0033).
- `op=load.admission` lines (`granted`, `released`, `pressureRaised`, `memoryHold`) let a
  tour and the scorecard read every turn (ADR 0015).

## Retirement proof

Retired only by a superseding ADR with tours on the reference library that show two heavy
loads at once no longer push the catalog out of memory (for example loads that hold far less,
or a minimum supported Mac with far more memory), or that the kernel reports a load's cost or
a rise in available memory directly.

## Reversal plan

Start the owners when the catalog's load returns, drop `LoadAdmission`,
`LoadAdmissionMachine` and each owner's `run(_:)` turn, and let the owners' tasks inherit the
window's priority. One change to the window model and the owners; ARC-065 is retired, and the
measurements in Context say what returns.
