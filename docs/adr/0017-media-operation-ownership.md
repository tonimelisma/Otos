# 0017. Media Operation Ownership

- Status: accepted
- Date: 2026-07-14

## Context and problem

Import and library reorganization both cross a failure-sensitive boundary between
filesystem mutation and catalog persistence. Their executors need durable journals,
while catalog settlement must remain atomic with journal clearance. The initial
implementation placed journal transactions, scan exclusion, filesystem cleanup,
and recovery interpretation together on `CatalogStore`, obscuring which owner was
responsible for the filesystem lifecycle.

## Decision drivers

- Catalog and journal settlement are one durable transaction.
- One owner per side effect: filesystem effects have one operation-specific owner, and Store
  stays the catalog authority, not an operation orchestrator.
- A failure leaves the library and the catalog as they were, and recovery is journal-driven.
- The import bar draws only facts one owner holds, for as long as its source session lives.
- No abstraction without a second implementation.

## Considered options

Where operation persistence and filesystem recovery live:

### Store owns catalog transitions; operation executors own filesystem effects (chosen)

- Good: one transaction owner for rows and journals; filesystem effects and recovery decisions
  live beside normal execution decisions.
- Bad: Store exposes a set of semantic durable transitions per operation.
- Failure modes: a rollback that cannot put a file back marks the component `blocked` and
  keeps the root under the lease until recovery resolves it.

### Separate media-operation persistence actor

- Good: operation state apart from catalog state.
- Bad: a second persistence actor would split ownership of transactions that must update both
  operation journals and catalog rows atomically. Restoring atomicity would need a lower
  transaction owner or would let the operation actor mutate catalog truth, creating more
  coordination without an independent operation-store requirement.
- Failure modes: a journal and its catalog rows settled in different transactions.

### Keep filesystem recovery on `CatalogStore`

- Good: one owner for everything an operation touches.
- Bad: directory enumeration, staging deletion, directory creation, and journal-phase
  interpretation do not require catalog ownership. Keeping them on Store makes it an
  operation orchestrator and mixes filesystem effects into the catalog authority.
- Failure modes: no clear owner for the filesystem lifecycle.

### Protocol abstractions around Store transitions

- Good: a seam for a second implementation.
- Bad: there is one concrete catalog owner and no second production implementation.
  Protocols would add an abstraction without changing ownership or reducing current
  complexity.
- Failure modes: none beyond the extra layer.

Where an import's outcome is drawn once its card is gone:

### Log the outcome and discard it with the session (chosen)

- Good: one presentation lifetime, the session's.
- Bad: the outcome of a pulled card is not drawn anywhere.
- Failure modes: none; the batch row's grid shows what landed.

### Keep a detached outcome to draw on the batch row

- Good: the batch row could keep drawing the bar.
- Bad: the coordinator would snapshot an unresolved outcome under its batch ID when the card
  goes. Rejected (2026-10-01): a batch row shows that batch and nothing else. The snapshot
  would be a second, batch-keyed presentation lifetime beside the session's, and its only
  consumer would be a bar the user asked not to see there; the batch row's grid already shows
  what landed.
- Failure modes: two presentation lifetimes that disagree.

## Decision

The decision is implemented in `MediaOperationCoordinator` and the durable import and
reorganization journals owned by `CatalogStore`.

`CatalogStore` remains the sole owner of SQLite catalog truth. It exposes semantic
durable transitions for import and reorganization rather than table-oriented CRUD,
and owns every transaction that must atomically update catalog rows and journal
state. It also owns the typed reorganization lease because that lease directly
arbitrates Store-owned scans, filesystem-event reconciliation, and planning
revisions.

`MediaImportExecutor` owns one run's import filesystem execution: staging, byte
transfer, exclusive publication, and the run's card-erase sweep. `MediaImportRecovery`
owns what earlier processes left in the import and erase journals and runs once, at
`MediaOperationCoordinator.start()`, before any import of this process. A recovery run
inside each execution was rejected: an earlier execution of the same process could be
mid-copy, and recovering its rows removed its staging files and abandoned its journal
while it ran. Every staging file an entry creates — primary and companions — is
journaled before it exists, which is what lets recovery be journal-driven; the
directory sweep for unjournaled staging files that this replaced is gone. An entry
whose staging file will not go keeps its row as `abandoned` (cleanup owed, nothing in
flight) rather than leaving an unnamed file in the user's library. A landed entry's
card file is still erased on its own settle (ADR 0027), but by one ordered consumer
per run that takes the card's namespace lease and journals each erase in
`active_source_erase` exactly as the sweep does; erasing it from the copy worker
itself, without that lease and with the import row as its only journal, was the
replaced design. A card another owner holds keeps the file for the sweep. `ReorganizationExecutor` owns directory prerequisites,
filesystem observations, no-overwrite moves, and rollback. `LibraryReorganizationRunner`
owns the reorganization use-case sequence and interprets durable journal phases at
startup before Store starts saved-library scans.

### A reorganization component happens whole or not at all

Each dependency component is atomic against the library. A component that cannot
finish — a destination taken, a folder that cannot be created, a refused move, a
journal or settlement write that fails — is rolled back: every step it completed is
moved back newest first, every folder it created is removed once empty, and its
journal is deleted, so the library and the catalog are as they were before it. Only
then is the root's lease released. The run stops at that component; components that
settled before it stay settled, and later ones are never started.

Releasing the lease over a half-moved component was rejected: the next scan would
see moved files under new names and their catalog rows missing, purge those rows,
and lose the overlay the reorganization was carrying across (ADR 0008). Settling
the moved members alone was rejected too: a cycle's temporary hop would leave a
`.otos-reorg-*` file in the user's library (ARC-031).

A rollback that cannot put a file back (the original name was taken meanwhile)
marks the component `blocked`, keeps its journal, and keeps the root under the
lease. Startup recovery resumes every journal it finds — `prepared`/`moving` run
forward and settle, `filesystemComplete` settles, `rollingBack`/`blocked` roll
back — and a component that reaches an end state releases its lease. Any forward
failure during recovery rolls back, exactly as in a run.

### Identity remaps travel through the catalog

Settlement writes the component's identity remaps as a `pending_identity_remap`
batch in the same transaction that remaps the rows; the ordered-ID read that every
window publication makes returns the pending batches from the same read transaction.
A published state that shows a renamed identity therefore always carries the batch
that renamed it, and the window applies each batch to selection, focus, compare pair
and painted tiles before comparing the new order with the old, then acknowledges it,
which deletes it. Returning batches from the run was rejected: a run that stopped
partway dropped the batches it had settled, and a projection publication could reach
the window before the run returned, pruning the selection and blanking tiles.
Batches left by a previous process are cleared when the catalog loads; no window of
that process remains to apply them.

The import and reorganization journal files remain non-owning SQL/mapping helpers.
They execute only inside Store-owned transactions and perform no filesystem work,
recovery sequencing, notification, or actor coordination.

### Presentation ownership

`MediaOperationCoordinator` is also the sole owner of every fact the import bar
renders (`MediaOperationSourcePresentation`, `docs/design/import-bar.md`), not only
of execution itself: the typed failure reason (`MediaOperationFailureReason`,
replacing a raw `String` the view used to print verbatim), the destination display
name, the batch of the attachment's latest run once it holds an item (`runBatchID`: the
batch row draws the card's bar, and its sidebar indicator reads it while the run
executes), and the
settled attachment's copied count / clean flag / incomplete-item identities.
`ImportBarPresentation.map` is a pure function of that presentation; it owns no facts
of its own.

A presentation lives exactly as long as its `SourceSession` (held by `ImportSessionMachine`), which does not outlive
its source. The bar is drawn on the card's own sidebar row and on its latest run's
batch row, and only while the card is attached (`import-bar.md` "Where the user is
standing"), so once the card is gone there is no surface for its outcome: the coordinator logs it (`op=import.outcome phase=settled`) and discards it.
If execution was still active, its actual task moves through `drainingExecutions`;
the eventual result settles the old batch in the journal and the log without mutating
a replacement session at the same path.

One fact is deliberately *not* coordinator-owned: whether a Cancel is currently in
flight for a source (the bar's transient "Stopping…" state). Nothing about it
outlives the view session, no other consumer needs it, and the coordinator has no
natural moment to clear it that is not already the view's own moment (the next
presentation frame that leaves `.executing`). It lives on `CatalogWindowViewModel`
as ordinary MainActor UI state, the same tier as `sessionPreferencesBySource`.

## Consequences

- Catalog and journal settlement remain one durable transaction.
- Filesystem effects have one operation-specific owner.
- Recovery decisions live beside normal execution decisions.
- Store retains only the cross-subsystem lease that protects its own scan state.
- Operation APIs describe state transitions rather than exposing journal-table CRUD.
- The bar's mapper (`ImportBarPresentation.map`) needs no store, coordinator, or
  ViewModel reference; every fact it draws from is already on the presentation it
  is handed.
- A card pulled mid-execution settles its old batch through the owned execution
  task and is logged; the live replacement attachment, if any, remains independent.

Import workers hash their completed primary staging file before publication. The
optional canonical digest is a field on `ActiveFileOperation`, is persisted before
the ready-to-publish phase, and is settled with the destination row by Store. This
adds no operation owner or queue. The planner uses only live destination occupancy,
size, and expected mtime; neither the digest nor import provenance affects a
disposition.

## Confirmation

- ARC-031, ARC-046, ARC-047, ARC-048 and ARC-051 tests: `MediaImportExecutorTests`,
  `ReorganizationExecutorTests`, `LibraryReorganizationRunnerTests`,
  `MediaOperationCoordinatorTests` and its `Cancel`, `Progress`, `SourceRead` and
  `Adversarial` suites, `IdentityRemapUITests` (remap batches applied before the order is
  compared) and `ImportBarPresentationTests` (the mapper as a pure function of the
  presentation).
- Review rule: the journal helpers perform no filesystem work, recovery sequencing,
  notification or actor coordination, and execute only inside Store-owned transactions.

## Retirement proof

A second catalog owner, or an operation whose journal need not settle atomically with catalog
rows, shown in a superseding ADR; until then the single transaction owner is what keeps a
failed operation from losing overlay (ADR 0008).

## Reversal plan

Moving recovery back onto Store means folding `MediaImportRecovery` and
`LibraryReorganizationRunner`'s journal interpretation into `CatalogStore` and keeping the
journal tables as they are; no schema change. Splitting persistence into its own actor would
need a transaction owner beneath both and is a redesign, not a reversal.
