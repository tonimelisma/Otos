# 0032. Owner state changes synchronously, a request is a counter, and intents arrive in order

- Status: accepted
- Date: 2026-10-23

## Context and problem

Plan 0106 replaced elapsed-time waits in tests with owner-reported facts. Under load, each
hang that appeared traced to a product defect in how an owner kept state across an `await`,
not to a slow machine (`docs/research/2026-10-05-owner-state-reentrancy-and-ordering.md`):

- `CatalogProjection` cancelled a running build to start a newer one. A cancelled GRDB read
  throws `CancellationError`, the build's `catch` turned that into `[]`, and an empty
  catalog was published as fact.
- `MediaOperationCoordinator` copied a session across store reads and wrote the copy back,
  erasing the dirty mark a scan batch set mid-build, so a stale empty plan became final.
- Both kept "work is needed" in booleans that a finishing operation cleared, erasing a
  request made while it ran.
- User intents each started their own `Task {}`, which Swift does not order (SE-0431
  excludes implicitly-isolated tasks), so "change the destination, then Import" could
  arrive reversed.
- This target compiles with `NonisolatedNonsendingByDefault`, so a `nonisolated async`
  call runs on its caller's actor: the destination walk held the coordinator actor for
  285–324 ms and a subtree rescan held the store actor up to 995 ms
  (`docs/research/2026-10-23-actor-hold-during-blocking-work.md`).

An actor is reentrant: at every `await`, other messages run and change its state
(SE-0306). Writing code as if an `await` were an atomic step is the one mistake behind
all of these.

### MECE Decision Scope

This ADR owns how an owner (an actor or a main-actor view model) keeps state across
suspensions, how work is requested and covered, how user intents reach an owner, and where
blocking work runs. It defers publication cadence and the projection's read model to ADR
0005 and ADR 0011, the import session's lifecycle to ADR 0017, ADR 0019 and ADR 0021,
catalog persistence and scan leases to ADR 0002 and ADR 0008, and enrichment pacing to ADR
0009.

## Decision drivers

- An `await` is never treated as an atomic step: owner state survives reentrancy (SE-0306).
- A request made while work runs is never lost, and an error is never published as a fact.
- User intents reach their owner in the order the user made them.
- Blocking work never holds an actor or starves the cooperative pool.
- Interleavings and quiescence are tested as facts, never with time.

## Considered options

### Synchronous state, revision counters, ordered intents, reported quiescence (chosen)

- Good: closes the class, not the instance: stale copies and lost requests become
  inexpressible, and pure transitions are testable without real stores or temp folders.
- Bad: every owner follows one of two shapes, and some rules (rule 6, pool sizing) can only be
  enforced by review.
- Failure modes: a forgotten settle point; the idle guard finds that as a hang.

### Keep fixing instances found by stress loops

- Good: no rework of existing owners.
- Bad: one finding per ~10 minutes under load, and the class remains.
- Failure modes: the next hang under load is the next instance.

### Serialize each actor with an async lock or queue

- Good: removes interleaving inside one actor.
- Bad: that reintroduces the deadlocks reentrancy exists to prevent and holds UI intents
  behind long builds.
- Failure modes: deadlock, and intents that wait for a build.

### Only swap `isDirty` for a counter and add an `inout` mutate helper

- Good: it closes the lost request.
- Bad: it leaves stale copies expressible, and the transitions stay mixed with I/O, so they
  still need real stores and temp folders to test.
- Failure modes: a stale copy written back across an `await`.

### A third-party deterministic test executor

- Good: deterministic schedules without seams.
- Bad: it needs a dependency decision and replaces production interleavings with a test-only
  schedule; injected events test the real ones.
- Failure modes: tests pass on a schedule production never runs.

### `Task.immediate` for ordered intents

- Good: an intent starts before the caller continues.
- Bad: SE-0472 gives no ordering between two such tasks after their first suspension.
- Failure modes: two intents still arrive reversed.

### Judge a background owner settled by a quiet window (no write for a few seconds)

- Good: needs nothing from the owners.
- Bad: time is then a stand-in for a fact every owner holds (ADR 0033).
- Failure modes: a slow pass reads as settled, and an owner that rereads a set on each wake but
  writes nothing passes.

### A quiescence hook per owner

- Good: each owner reports in its own terms.
- Bad: twelve shapes of one fact; one protocol and one bookkeeping value make a forgotten
  settle point the only way to be wrong, and the idle guard finds that as a hang.
- Failure modes: a hook that disagrees with the owner's real state.

### Walk again on every wake and skip what is paced

- Good: each skip is cheap.
- Bad: the walk reads every paced row to find it (86,243 rows over 2,696 pages for the preview
  face reader on a catalog of the reference shape), and the owner already holds the deadline
  that would end it.
- Failure modes: a ring with nothing new reads the whole backlog.

## Decision

1. **State changes are synchronous.** An owner's state changes only in non-`async` code. An
   async operation takes the inputs it needs as values, does its awaits without touching
   owner state, and hands its result back as an event. The event is applied synchronously,
   and only after checking that it still belongs to the identity it was started for
   (attachment, build generation, batch, scan lease). No owner keeps a copy of its state
   across an `await`. `ImportSessionMachine` is the model: `handle(_:)` is the only writer
   and returns the effects the shell performs.
2. **A request is a revision, never a boolean.** Each request does `requested &+= 1`. Work
   records the `requested` it started from when it is *taken up* and covers exactly that;
   when it finishes the owner starts again if `requested != covered`. Nothing decrements or
   clears `requested`. Quiescence is `requested == covered` with nothing in flight.
3. **One loop per owner, woken by a doorbell.** The doorbell is a
   `.bufferingNewest(1)` `AsyncStream<Void>`; every producer yields to it and one task runs
   the passes. Newer work never cancels older work: the older result is checked against its
   identity when it completes and dropped if stale. Cancellation is for teardown, detach
   and shutdown, and for one more case: unpublished work answering a request the user has
   left. A user's intent cancels the work in flight that does not answer what they now ask
   — `CatalogProjection`'s build of a scope left, or its options read for a row left — in
   the synchronous step that applies the intent, because waiting for it is waiting for an
   answer nobody will see (ADR 0005). Published work is never cancelled, a store change
   cancels nothing, and a cancelled operation's result is never published, even if it
   finishes. A loop that
   waits indefinitely holds its owner weakly and ends when the upgrade fails.
4. **An error is not a fact.** A failed read publishes nothing: the last published state
   stands, the request stays outstanding, and the error is logged with `errorOperation`.
   No `catch` or `try?` substitutes `[]`, `0`, `.empty` or `nil` for a value a user sees; a
   value that is genuinely unknown is optional and shown as unknown. SwiftLint rule
   `error_becomes_value` rejects `try? … ?? []/0/""/false/.empty` anywhere in the app,
   `discarded_async_error` rejects a `try? await` statement that drops a failure, and
   `projection_catch_substitutes_value` rejects the `catch` form in the projection.
5. **Intents to an owner travel in one ordered channel.** Commands (must not be dropped,
   must stay in order) use one `.unbounded` `AsyncStream<Intent>` with one consumer.
   State-valued intents (only the newest matters) use `.bufferingNewest(1)`. Never one
   plain `Task { await owner.intent() }` per intent. An intent that starts long work returns
   when it is applied, not when the work ends, so the next intent is never queued behind it.
   Platform reports (DiskArbitration, ImageCaptureCore delegates) are intents too: the
   callback yields into its owner's stream. SwiftLint rule `unordered_main_actor_hop`
   rejects a bare `Task { @MainActor … }` started from a callback; where an API documents
   the main thread, `MainActor.assumeIsolated` asserts it instead of hopping.
   A callback claims no isolation the platform does not give it: a closure handed to an
   API whose parameter is a plain block (a dispatch source's handlers among them) inherits
   the isolation of the context that formed it, and Swift checks that isolation at the
   closure's entry, so a delivery on the platform's own queue traps in
   `_dispatch_assert_queue_fail`. SwiftLint rule `dispatch_handler_claims_isolation`
   requires a dispatch source's handler to be written `{ @Sendable … }`.
   `unowned_view_model_task` rejects a bare `Task {}` started per call in view-model code:
   such work is a named task property cancelled at teardown, or a stream's one consumer.
6. **Blocking work leaves the actor explicitly.** Filesystem walks, planning, decoding and
   hashing enter through `@concurrent`, `Task.detached`, a task-group child, or a dedicated
   queue. A comment saying "off the actor" or "off main" names which. The first three run on
   the cooperative pool, which gives each priority one thread per core, so they carry work
   that computes. Work that waits — a copy, a device or network read, anything that holds
   its thread while the volume or peer takes seconds — runs on a dedicated queue: eight held
   copies on the pool took every thread of an eight-core Mac, and a visible tile's
   few-millisecond read waited 7–25 s for one
   (`docs/research/2026-11-15-small-scope-reads-and-tile-waits.md`). What starves the pool
   is how many tasks hold a thread at once, at the priority of user work, for how long —
   eight two-second tasks at `.userInitiated` delayed a user read up to 1.8 s whether they
   blocked or computed, and the same tasks at `.medium` or `.utility` never did — and every
   owner the window model starts runs at `.userInitiated`, inherited from the main thread
   (`docs/research/2026-11-15-cooperative-pool-holders.md`).
7. **Interleavings are tested deterministically.** Every `await` in an owner is a place
   another event can arrive, so each gets a test that delivers an event exactly there: a
   sequence of `handle(_:)` calls for a pure machine, a seam that parks the async work for
   an actor. Tests never use time to create an interleaving and never wait with a deadline.
8. **A background owner reports its quiescence as a fact.** Each background owner
   (`QuiescentOwner`) keeps its requests, its pass in flight, the Store changes delivered to
   it against those it acted on, and the wake it keeps armed in one `OwnerActivity`, and is
   quiescent when every request is covered by a pass that succeeded, no pass runs, every
   delivered change was acted on (`CatalogStore.DeliveryCount`), and it holds no work in
   flight of its own. `untilQuiescent()` returns at once when that holds, or in the step that
   makes it hold; nothing polls it. An owner that keeps a wake armed while it owes nothing — a
   backoff, a retry pacing, a poll, the projection's cadence — is quiescent and names that
   wake (`OwnerWake`), so a caller asserts "quiet until it" instead of waiting it out. A
   doorbell rung from outside the owner's isolation counts each ring as it rings
   (`RequestCount`). Several owners are quiescent at one instant when each, read twice, holds
   with one revision and the Store announced nothing between
   (`BackgroundOwnerQuiescence.untilQuiescent`). What an owner did is counted in its own units
   (`OwnerWork`: passes, reads, rows, rows written), so a test bounds what one round of its
   wake path costs without timing it. The window starts its owners through one value,
   `BackgroundOwnerSet`, which the idle guard runs too, and logs `op=owners.quiescent` when
   they first all owe nothing. A walk over a long backlog is one pass from its first page to
   its last (`PhotoDescriptionWriter.drain` describes every owed still before it returns), so
   on a library with hours of descriptions or text to read that owner is never quiescent in a
   session and `op=owners.quiescent` never comes; an armed `time:` wake does not count
   against quiescence. So that is explained by a fact, every owner's bookkeeping is also
   readable whatever it holds (`OwnerStatus`: requests owed, passes running, changes not
   acted on, work in flight, wake, work done), and a tour logs it at its end
   (`op=owners.status phase=sessionEnd`, one `op=owners.pending` line for each owner that is
   not quiescent), which the scorecard prints under the launch.

   Weaker facts answer callers that need less than quiescence, each reported by the owner
   the same way and resumed in the step that makes it hold. **Settled** (`settledFact`):
   quiescent, or everything it owes, runs and holds is its backlog, which the owner says from
   its own state (`worksBacklog`). **Covered** (`untilCovered(_:)`): the pass answering one
   request succeeded, whatever was asked since; monotone, so one build a caller needs is never
   put off by later requests. **Caught up** to a moment (`untilCaughtUp(throughDelivery:)`):
   the owner has acted on the Store changes yielded to it by then, and then covered every
   request it had taken (its `owedMark`, which an owner that counts its requests itself, the
   projection, supplies), with no work of its own in flight; or it is settled. Several owners
   are caught up to a moment when each is, waited on in turn in their start order, so a
   request one makes of a later one while answering is in the later one's mark. A launch's
   settlement stages are built from these (`LaunchSettlement`). Settled at one instant is not
   one of them: on a library whose enrichment backlog lasts hours, every batch it writes asks
   the owners that read it for another pass, so they were never all settled at once and a
   160,000-photo library never reached the stage; each of them still covers what it owed at a
   moment.

   A request covers what the owner owes, not a fresh look. An owner that cannot make progress
   on a row now — a still paced after a failed read, a model that would not load — holds
   that fact with the deadline or event that ends it, arms its wake on that alone, and reads
   nothing before it: a ring that brings no change of what it reads and no deadline reads
   nothing (`PreviewFaceDebt`, `PhotoDescriptionWriter`'s owed walks, the search index's
   wait for its retry, enrichment's parked rows, `PeopleGallery`'s owed reads). A change that names its rows owes those
   rows; one that names none owes the whole walk.

   A wake an owner names is an input like a change. When a named deadline comes due — a
   retry's backoff after a failed download — the work it owes runs, ring or no ring, so a
   caller measuring a ring with nothing new reads the deadlines the owners named when they
   settled and runs the round again when one came due within it, never waiting it out.

## Consequences

- `CatalogProjection` is one loop with two counters; a failed build publishes nothing
  (ARC-019). `MediaOperationCoordinator` is a shell around `ImportSessionMachine`
  (ARC-047). Import intents, trash undo/redo and prompt answers, and execution progress are
  ordered streams (ARC-047, APP-039).
- The trash queue treats a failed read as unknown and never moves an item the user took
  back (ARC-058); the preview loader never hands a request a smaller decode than it asked
  for (APP-040).
- A new owner copies one of the existing shapes instead of inventing a flag: the doorbell
  loop (`CatalogProjection`, `MaterializationCoordinator`) or the pure machine
  (`ImportSessionMachine`).
- `.swiftlint.yml` rejects the one syntactic form of rule 4 that can be matched precisely
  (a `catch` in `CatalogProjection*.swift` that assigns or returns `[]`, `.empty` or `0`).
  A rule for rule 6 ("`func … async` in a `Live*` type without `@concurrent`") cannot be
  made precise with a regex — it needs the type's isolation, and actors and `@concurrent`
  functions are both correct — so review carries it (CLAUDE.md, Code Review lens A). Nor
  can a lint count how many tasks a change runs at once or for how long, so review asks of
  every pool step a change adds: how many can run at once, at what priority, and for how
  long each holds its thread. Eight or more at `.userInitiated` that hold a thread for longer
  than a frame starve visible tiles; such a step either waits — and moves to a dedicated
  queue — or computes, and then runs below the priority of user work or with fewer at once.
  Every store query timed through `CatalogStore.timedRead` or `timedWrite` logs `waitMs`,
  `resumeMs` and the caller's `priority`, so a starved pool shows at the read's priority
  without a probe.
- A store read frees its connection from the connection's own queue as its body ends
  (`DatabaseReader.readFreeingConnection`, on GRDB's `asyncRead`). GRDB's async `read` frees it
  only once the reading task resumes on a pool thread of its own priority, so two utility reads
  that could not resume held both of the tiles' connections and a visible tile's read waited
  3.7 s for them (`docs/research/2026-11-15-cooperative-pool-holders.md`). No store code calls
  GRDB's async `read` directly.

## Confirmation

`script/lint.sh`, run by CI, enforces rule 4 with the SwiftLint rules `error_becomes_value`,
`discarded_async_error` and `projection_catch_substitutes_value`, and rule 5 with
`unordered_main_actor_hop`, `dispatch_handler_claims_isolation` and `unowned_view_model_task`
(`.swiftlint.yml`). Tests tagged `Validates:` ARC-019, ARC-047, ARC-058, APP-039 and APP-040
cover the owners named in Consequences; owner quiescence and the idle guard are covered by
`OtosTests/BackgroundOwnersIdleTests.swift` (ARC-066). Review rule: rule 6, and the pool
questions in Consequences, are carried by review (CLAUDE.md, Code Review lens A).

## Retirement proof

Retired only if Swift gives actors non-reentrant or ordered semantics that make these rules
redundant (an `await` that is atomic for owner state, ordered task start), shown on the
toolchain the app builds with.

## Reversal plan

None in parts: each rule closes a defect class recorded in the research cited above, and
undoing one reopens it. Dropping a rule means removing its SwiftLint rule from
`.swiftlint.yml` and the tests that deliver events at its `await`, in a superseding ADR that
says what replaces it.
