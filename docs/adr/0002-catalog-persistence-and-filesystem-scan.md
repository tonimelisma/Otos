# 0002. Catalog Persistence And Filesystem Reconciliation

- Status: accepted
- Date: 2026-07-10

## Context and problem

Otos needs an app-owned catalog for user-selected media roots. Originals remain
read-only on disk, while Otos stores catalog state in Application Support.

This ADR decides the initial catalog persistence layer, the exact filesystem
facts stored in SQLite for scanned media assets, and how scan updates reach
SQLite and SwiftUI. It does not decide metadata extraction, thumbnail
generation, thumbnail storage, preview storage, editing state, export state,
or the full library-root access schema.

Verified repo facts:

- `CatalogStore` is the single actor owner of GRDB, root runtime state, scan
  lifecycle, filesystem-event coalescing, and Store-owned catalog query APIs.
- File-backed catalog locations use a GRDB `DatabasePool`; `.inMemory` test
  locations use a GRDB `DatabaseQueue`.
- SQLite is the per-asset working set. The Store keeps root identity,
  availability, scan lifecycle, and notification state resident, but it keeps
  no resident per-asset map and publishes no raw catalog snapshots.
- The current app is a SwiftUI macOS app with an instrumentation facade in
  `OtosKit/Support/Instrumentation.swift`.
- `docs/requirements.md` is the current implemented-requirements registry only;
  unimplemented catalog behavior belongs in ADRs and plans until it lands.
- Relevant current requirements include ARC-003, ARC-004, ARC-006, ARC-008,
  MED-001, MED-002, APP-001, and APP-006.

Verified macOS API facts from the configured Xcode 27 beta SDK:

- `FileManager.enumerator(at:includingPropertiesForKeys:options:errorHandler:)`
  returns a deep `DirectoryEnumerator` of `URL` values.
- The `includingPropertiesForKeys` argument identifies `URLResourceKey` values
  to prefetch and cache on returned URLs.
- The URL enumerator does not resolve symbolic links or recurse through symbolic
  links that point to directories.
- If the enumerated directory contains a mount point, the URL enumerator
  traverses the mount point.
- `URLResourceValues` exposes optional filesystem values such as
  `name`, `isRegularFile`, `isDirectory`, `isSymbolicLink`, `creationDate`,
  `contentModificationDate`, and `fileSize`.
- `NSURLContentTypeKey` returns a `UTType` for a file-system resource.
- `NSURLFileIdentifierKey` is the file system's internal inode identifier for
  an item and is not stable across all file systems or mounts.
- `NSURLFileContentIdentifierKey` is a 64-bit APFS value that identifies a
  file's content data stream.
- `NSURLFileResourceIdentifierKey` and `NSURLVolumeIdentifierKey` are not
  persistent across system restarts, so they are not durable catalog keys.

Captured user guidance for verification:

- Use SQLite for the catalog.
- Use GRDB as the Swift SQLite access layer.
- Keep the app as simple as possible.
- Performance-oriented complexity comes after correctness, simplicity, and
  clear ownership.
- Keep the initial model simple: one authoritative row per scanned media asset.
- Begin the asset row with exactly defined filesystem facts.
- Remove metadata and thumbnail fields from this ADR because their shape is not
  known yet.
- Do not include guesses, speculative fields, or future schema placeholders.
- Everything stored in the SQLite catalog should be loaded into the in-memory
  catalog working set until evidence or an explicit requirement proves
  otherwise.
- During filesystem scans, a walk's first `CatalogScanner.firstBatchCount` (256)
  files are written as soon as the walk has them; after that SQLite writes happen
  on a time cadence, not based on the number of scanned files. ADR 0011 currently
  sets this background cadence to roughly one second.
- During filesystem scans, SwiftUI-visible updates happen on Projection's
  background publication cadence, not based on the number of scanned files. ADR
  0011 currently sets this background cadence to roughly one second while direct
  user query intents publish immediately.
- ADRs should have clear MECE scope: each decision record owns one coherent
  decision area, names adjacent decisions, and does not decide unrelated future
  architecture.
- The filesystem is the source of truth for current library and media
  existence.
- Do not generate Otos UUIDs for media assets in the initial catalog.
- Do not store individual filesystem scan records in the catalog.
- Filesystem scans are idempotent reconciliation operations.
- If a completed scan of a library root does not observe a previously cataloged
  file at that root-relative path, delete that media asset row.
- Do not store first-seen, last-seen, or missing-since scan markers.
- Do not store filesystem identifier fields in the initial media asset row
  unless a current requirement names a use for them.
- Store the scanner's current filesystem fact set plus `name` and
  `creationDate`; do not broaden the schema to every available URL resource
  value.

### MECE Decision Scope

This ADR owns:

- SQLite as the catalog persistence choice.
- GRDB as the Swift SQLite access layer.
- GRDB connection ownership: `DatabasePool` for file-backed locations and
  `DatabaseQueue` for `.inMemory` tests.
- SQLite as the per-asset working set, with Store-owned query APIs instead of a
  resident per-asset map.
- The exact initial filesystem scan schema for media asset rows.
- The macOS filesystem resource keys requested during the initial scan.
- The time-based cadence for filesystem scan SQLite flushes.
- The time-based cadence for SwiftUI-visible filesystem scan updates, as refined
  by ADR 0011's two-tier publication model.
- Scan-time media eligibility: which regular files become `media_asset` rows based on
  `NSURLContentTypeKey` and `UTType` conformance.
- The change journal: each fixed library's stored FSEvents position, and the
  launch decision to replay its history or walk it ("Change Journal").
- Running-app filesystem watching: macOS FSEvents are hints acted on as they
  arrive, one pass per root at a time. Store
  accumulates typed dirty scopes (file / subtree / root) per root and reconciles
  the narrowest safely known scope. Events during an active lease retain their
  granularity in the next dirty generation instead of forcing a full-root rescan.

This ADR references, but does not own:

- The existence of a selected library-root record that library-root access work
  defines.
- `library_root_id` as a reference to that selected library-root record, without
  deciding the root identifier format or generation policy.
- Read-only treatment of user originals, which is already owned by MED-001.

Separate ADRs or specs must own:

- Filesystem access policy, root registration, root display names, and root
  restoration.
- Move and rename detection.
- Metadata extraction, metadata schema, metadata freshness, and enrichment
  scheduling (ADR 0009).
- Thumbnail generation, thumbnail storage, thumbnail schema, thumbnail
  freshness, and enrichment scheduling (ADR 0009).
- Identity-grid publication and visible detail reads (ADR 0010).
- Camera package, AVCHD, XAVC, or other compound media-container import
  workflows.
- Preview, render, edit, export, analysis, embedding, or search-index storage.
- Per-path incremental filesystem-event catalog updates (V2).
- Scan diagnostics stored in SQLite as product state.
- Any decision to make filesystem-provided identifiers durable media identity.

## Decision drivers

- Correctness, simplicity and clear ownership first; performance-oriented complexity after.
- The filesystem is the source of truth for current library and media existence.
- Store only exactly defined current filesystem facts: no guesses, speculative fields or
  placeholders.
- Scans are idempotent reconciliation, not durable entities.
- No main-actor filesystem traversal or database work.

## Considered options

Five questions: the persistence layer, where the per-asset working set lives, how many
database files, what identifies a media asset, and what a scan is.

The persistence layer:

### GRDB with app-bundled SQLite (chosen)

- Good: migrations, transaction ergonomics, and explicit database-reader/database-writer
  boundaries (`DatabasePool` with WAL for files, `DatabaseQueue` for `.inMemory` tests).
- Bad: a third-party Swift package dependency.
- Failure modes: GRDB types leak past the catalog owner; views and scanner workers depend on
  Otos-owned catalog interfaces and values instead (Reversal plan).

### Raw sqlite3

- Good: no third-party Swift package dependency.
- Good: maximum control over SQLite configuration, statements, and transactions.
- Bad: high boilerplate for statement preparation, binding, decoding, migrations,
  transactions, and error handling.
- Bad: less idiomatic Swift API surface for a SwiftUI macOS app.
- Failure modes: statement lifetime bugs, missed finalization, accidental main-actor database
  work, and inconsistent migration behavior.

### SQLite.swift

- Good: Swift wrapper over SQLite with a lightweight query-builder style.
- Good: easier than raw sqlite3 for simple CRUD.
- Bad: less complete than GRDB for migrations, transaction ergonomics, and explicit
  database-reader/database-writer boundaries.
- Failure modes: later catalog work forces a second local persistence abstraction around the
  wrapper.

Where the per-asset working set lives:

### SQLite, read through Store-owned queries (chosen)

- Good: one representation of each asset; root runtime state stays resident in Store, while
  order, visible detail, metadata detail and enrichment candidates are read through
  Store-owned queries (ADR 0010).
- Bad: every read is a query, so read cost is the Store's to measure and bound.
- Failure modes: a window read waits on a background read's connection; ARC-067 forbids it.

### GRDB With Query-Backed SwiftUI State

- Good: SQLite remains the only live catalog state.
- Good: reduces duplicated in-memory representation.
- Bad: adds observation/query-projection decisions before the first catalog behavior proves
  it needs them.
- Bad: conflicts with the simplicity-first guidance to retain the SQLite catalog in memory
  until proven otherwise.
- Failure modes: SwiftUI view code becomes coupled to database query shapes.
- Failure modes: observation invalidation becomes the first catalog architecture problem.

### GRDB With Full In-Memory Catalog Working Set (superseded by ADR 0010)

- Good: kept SQLite explicit and durable while preserving simple early SwiftUI reads.
- Good: avoided paging and database-observation complexity before evidence proved the first
  catalog model insufficient.
- Bad: created two representations that had to remain synchronized: SQLite durability and
  the in-memory working set.
- Bad: full startup load and full-map publication became visible work as catalog rows and
  enrichment churn grew.
- Bad: memory pressure became the app's responsibility as catalog columns grew.
- Failure modes: a write could succeed in memory but fail on disk, or succeed on disk but not
  update memory.
- Failure modes: later schema work could add large columns without revisiting the in-memory
  loading rule in a separate decision.

Superseded by [ADR 0010](0010-store-owned-query-catalog-and-identity-grid.md), which keeps
SQLite as the per-asset working set and routes order, detail, metadata, and enrichment
selection through Store-owned queries.

How many database files:

### One catalog file (chosen)

- Good: a commit is atomic; triggers, foreign keys, cascades and renames reach every table,
  and the window's queries join tables in one file.
- Bad: derived products grow the one file; narrow tables and a compaction answer the cost.
- Failure modes: none the ADR records beyond the file's size.

### Derived Data In Separate Database Files

Keep derived products (face vectors, search vectors, descriptions) in their own SQLite files
beside the catalog, joined by `ATTACH`.

- Good: none the ADR records beyond keeping derived products out of the catalog file.
- Bad: a trigger cannot name an attached table, a foreign key cannot cross files, and
  cascades and renames stop following. The window's queries join the tables a split would
  move (person scopes, Places, On This Day's exclusion).
- Failure modes: a commit across two WAL files is not atomic: of 150 `kill -9` runs, 60 left
  the files out of step under one `ATTACH` transaction, and 61 and 88 under two transactions
  in either order.

Rejected. A split inside the one file, with narrow tables and a compaction, removed the cost
measured instead (`face_embedding`, v66; `media_asset`'s narrow table, v71; the open's
compaction). Measured in `docs/research/2026-11-16-plan-0116-due-diligence.md`, P3. A derived
file outside SQLite is kept only where the catalog stays the side that cannot be wrong (ADR
0048's search vector file, ADR 0047's face vector file).

What identifies a media asset:

### Library root and root-relative path (chosen)

- Good: matches the filesystem as the source of truth; no app-owned identity to keep in step.
- Bad: identity across moves and renames is not answered here; move and rename detection
  belongs to a separate decision.
- Failure modes: later work treats a stored path as a permanent identity rather than the
  current location (ADR 0003).

### Durable File IDs As Asset Identity

- Good: could preserve identity across renames when a stable filesystem identifier is
  available.
- Good: could help detect hard links, APFS clones, or content-sharing cases in a later
  feature.
- Bad: `NSURLFileResourceIdentifierKey` and `NSURLVolumeIdentifierKey` are explicitly not
  persistent across system restarts.
- Bad: `URLResourceValues.fileIdentifier` is not globally stable across all file systems or
  mounts.
- Bad: `URLResourceValues.fileContentIdentifier` identifies an APFS content data stream, not
  the file's path identity.
- Bad: move and rename identity is a separate product behavior, not required for the initial
  filesystem scan catalog.
- Failure modes: a filesystem-provided identifier is treated as a permanent media identity
  when Apple does not define it that way.

### Generated Media UUIDs

- Good: could provide a compact internal handle for future overlays that need stable identity
  independent of path.
- Good: could make foreign keys simple if later tables attach to media assets.
- Bad: adds app-owned identity before a current requirement needs it.
- Bad: makes the catalog look more authoritative than the filesystem for media existence.
- Bad: requires behavior decisions for moves, renames, deletes, and reappearing files that are
  outside this ADR.
- Failure modes: a stale UUID row survives after the filesystem no longer contains the file.
- Failure modes: later features depend on UUID stability before the product defines what file
  identity means across moves or renames.

What a scan is:

### An idempotent reconciliation (chosen)

- Good: rows observed are inserted or updated, rows not observed after a completed scan are
  deleted, and a cancelled or failed scan preserves the catalog.
- Bad: no history of when a row was first seen, last seen or went missing.
- Failure modes: a scan callback acts for a root it no longer owns; callbacks must still own
  the same root path, private root-row instance and lease generation (Consequences).

### Durable Scan Records

- Good: would support audit history, resumable scans, or detailed diagnostics if Otos treated
  scans as product entities.
- Good: would explain when a row was first seen, last seen, or marked missing.
- Bad: treats an idempotent reconciliation operation as a durable domain entity.
- Bad: adds scan IDs, scan status, first-seen, last-seen, and missing-since state outside the
  current product model.
- Bad: preserves missing-file history when the current desired behavior is to delete missing
  rows after a completed scan.
- Failure modes: later work reads scan history as authoritative product state.
- Failure modes: a cancelled or failed scan accidentally marks files missing.

## Decision

Use GRDB with app-bundled SQLite as the catalog persistence layer.

Create one app-owned catalog owner that owns the GRDB writer, root runtime state,
scan lifecycle, and catalog query APIs for the app lifetime. Open the database at
launch, initialize the clean current schema, load saved roots and counts, and
treat SQLite as the durable per-asset working set after relaunch and crash
recovery.

Use `DatabasePool` with WAL for file-backed locations so Store-owned projection,
grid-detail, and enrichment reads can run alongside serialized writes. Keep
`.inMemory` test locations on `DatabaseQueue`, because GRDB pools require files. An
in-memory catalog has no history: it starts as a copy (SQLite's backup) of one empty catalog
the migrator brought to the current schema once in the process
(`CatalogStore.emptyCatalogAtCurrentSchema`), so a test host that opens hundreds of them does
not run every migration for each. A test's store on a new file starts the same way, from a
file template the test support migrates once per process; tests about migrations open from
nothing.
File-backed pools use `maximumReaderCount = 8` (`CatalogStore.readerCount`), in two lanes
(`CatalogReadLanes`). A window read — a scope's order, counts and filter
options, the visible tiles' details, the Info pane, a user's act — enters the pool at once.
A background read — enrichment's claims, the candidate walks, the People, duplicates and
search builds — first takes one of four turns (`CatalogReadAdmission`), so background reads
hold at most four readers and a window read always finds one of the other four free. The
admission is the Store's: a waiter holds no lock and no connection, a cancelled waiter leaves
the queue, and a turn is given back on the connection's queue as the connection goes back,
on every exit. The lane is the caller's: an owner reads through the handle it was given
(`CatalogStore.windowReads` or `.backgroundReads`), a Store read takes the handle's
`CatalogReadLane`, which only a handle makes, and a Store read reaches a connection only
through `reader(for:)` (lint `read_outside_lane`). Before the lanes, four shared readers were
held for seconds at a time by background reads, and a visible tile's detail read waited
2.5–4.5 s for one with 0 ms of its own work
(`docs/research/2026-11-14-scope-switch-and-background-laps.md`); a second, read-only pool of
two readers for the tiles and the inspector fixed only those two reads, and the window's
order and options still waited (window waits 1.9 s at p95 on a generated reference-size catalog
with every owner running). One pool with admission replaced it: measured on the same
reproduction, `docs/research/2026-11-16-window-read-lanes.md`. Rejected: a lower QoS for the
background readers (background work ten times slower in a loaded run, no window gain), and
more shared readers without admission (background work fans out to fill any count). It is
not a cache: every read is a SQLite read of the current WAL snapshot. A read reaches its
connection through the Store actor, so the Store keeps O(rows) work off itself: an order read turns
its rows into the window's IDs inside the read, on the connection's queue, because at
166,000 rows that mapping held the Store for half a second per read and every visible
tile's read queued behind it (`docs/research/2026-11-15-shared-reader-waits.md`). Every
connection, the writer as much as each reader, waits on SQLite's locks through a busy
handler of the Store's own (`ConnectionLockWait`, with GRDB's ten-second reader limit and
SQLite's own back-off), installed before the connection's first statement, and each wait
that begins writes `op=catalog.lock.wait` with the connection's name. A WAL connection
meets another connection's lock only rarely, and never one Otos is told the end of: the
last connection to a WAL file holds the file's exclusive lock while it closes, to checkpoint
the log and remove it (another process's `sqlite3 -readonly`, or a test's released store),
and a recovery of the log's index holds its locks while it runs. The first statement of an
open reads the schema, so it takes the file's shared lock; with GRDB's writer default, no
busy handler, a writer opened in that window failed the open at `PRAGMA synchronous` with
`SQLITE_BUSY` instead of waiting milliseconds for the close. Rejected: a wait on the writer
only (two mechanisms for one question), and leaving the writer to fail (a launch that meets
a closing connection then fails to open its catalog). A read's log line tells the wait for a
lock (`lockMs`) from the wait for a connection, and a detail read's line carries the wait
for the Store itself (`storeMs`). Every connection reports its transaction, first statement and
the Store's name for it to `CatalogConnectionActivity` through its SQLite trace, and a read
that waited a second or more writes `op=catalog.store.stall` as its body starts: its wait
split at the instant its connection began it, and, on `op=catalog.store.stall.holders`
parts beside it, what every other connection was running or ended during the wait
(`docs/research/2026-11-15-startup-read-stalls.md`). The WAL's checkpoint (below) never
waits for a read.
Do not add a second cache
layer or query-paging architecture until measurements or implemented
requirements prove the current Store-owned query model insufficient.

Store keeps the WAL bounded. SQLite resets its write-ahead log only at an instant no
reader is using it, so readers that overlap one another back to back — the window,
enrichment and the derived owners while a library or account is listed — starve its
automatic checkpoint and the log grows without end: 257 MB in the installed app during
a 147k-asset Immich first sync, 357 MB in a 100k-row listing probe whose log stayed at
25 MB with no reader (`docs/research/2026-11-12-listing-batch-cost.md`). After every
bulk write (a scan batch, a device- or source-listing batch, an enrichment batch) Store
reads the WAL file's size: a log SQLite keeps resetting is reused from its start, so
its file stays near one write's pages, and only a starved one keeps growing. The read is logged only when the file grew past the largest size logged since the last checkpoint (`op=catalog.database.wal phase=grew`): a reused log's file keeps its size, so a line per batch (586 in 20 minutes at 57 MB, under the budget) said nothing new. Past
`CatalogStore.defaultWALByteBudget` (64 MiB, about two and a half times the unstarved
high-water mark) Store runs a passive checkpoint on the writer (`op=catalog.database.wal
phase=checkpointed`). It copies into the database every frame no reader still needs, and it
neither waits for a reader nor holds one up: a read in flight keeps its snapshot and the
frames it pins. Once every frame is copied and the readers of older snapshots have finished,
the next write restarts the log from its start, and its commit truncates the file to the
writer's `journal_size_limit`, which is the same budget (or to that commit's own frames, if
more). The file therefore peaks at the
budget plus what is written during the longest read in flight, and returns to the budget
after it. On a generated catalog of the reference size, with a 20 s background read in flight,
a truncating checkpoint behind GRDB's barrier held every main-pool read for 20,055 ms; the
passive checkpoint took 3 ms and nothing waited, and with 17–25 s readers during heavy
writes the file peaked at 226–230 MB and returned to 64 MiB (the window read lanes' proof of
concept, `docs/research/2026-11-16-window-read-lanes.md`). A failed checkpoint is logged and the next bulk write retries.
Rejected: a truncating checkpoint behind GRDB's barrier (it waits for every read in
flight and holds every new one until it ends: the window stalls for as long as the longest
background read); pausing background reads, then truncating (no smaller file than the
passive form once the log restarts, and it adds a wait); a passive checkpoint after every
bulk write, under the budget too (it copies pages SQLite otherwise batches, every batch); a
periodic checkpoint (time standing in for the log's own size, ADR 0033);
`journal_size_limit` alone (it applies only when the log restarts, which needs every frame
copied first).

### Schema Migrations At Launch

The catalog opens, and migrates, before the window can show any of it: on the reference library's 2.5 GB
catalog the first launches after new migrations took 22–43 s against 9–86 ms for one with
none, and the log said nothing about the wait
(`docs/research/2026-11-15-catalog-open-cost.md`). So:

- **The open explains itself.** Store applies pending migrations one at a time, in
  registration order (`CatalogStore.applyPendingMigrations`), each between
  `op=catalog.migration phase=start` and `phase=finish … ms=` lines that name it and its step;
  `op=catalog.database.open` times every other step (`poolMs`, `schemaMs` — where SQLite
  recovers a log the last process left, `walBytesAtOpen` — `rootsMs`, `migrationsMs`,
  `thumbnailsMs`, `readerMs`), and `op=catalog.start`'s finish line carries `migrations` and
  `migrationsMs`. The open runs no integrity check, `optimize`, `ANALYZE` or checkpoint. The
  reads pin their plans on purpose (`INDEXED BY`, `CROSS JOIN`), and with statistics and the
  covering indexes present the planner still chose the wide table
  (`docs/research/2026-11-16-plan-0116-due-diligence.md`, P2), so no statistics are gathered.
- **The window says what the open is doing** (DES-121): Store reports the step and the
  libraries the catalog holds (`CatalogStore.openings`, newest value, one consumer), read
  before any migration with SQL every schema version answers.
- **A migration enforces foreign keys as it runs** (`foreignKeyChecks: .immediate`, every
  registration). GRDB's default turns enforcement off and then runs `PRAGMA foreign_key_check`,
  which reads every table that declares a foreign key — nearly the whole file, 0.6–1.5 s warm
  and 8.8 s cold per migration on the reference-shaped catalog — to find violations a migration
  that writes no key cannot cause. No registered migration rebuilds a table, deletes a row
  another table refers to or changes a referenced key, so with enforcement on no foreign-key
  action fires and the outcome is the default's. A migration that must rebuild a table
  (SQLite's twelve-step `ALTER TABLE`: v66's `face`, v71's `media_asset`) registers
  `.deferred` and says so: with enforcement on, dropping the old table would delete every row
  that refers to it by cascade. It runs on a migrator whose own whole-file check is disabled
  and checks what it rewrote — `foreign_key_check` of the tables it made, and, for
  `media_asset`, that the new table holds as many keys as the old one, all copied from it,
  so no row that refers to an asset lost it. A whole-file check would also refuse a catalog
  for a violation the migration did not make.
- **A migration costs only what its outcome needs.** It rebuilds only an index whose
  definition changes (each rebuild is a full scan and sort of its table, one per index), and
  writes rows while the indexes it changes are dropped, so each is built once over the written
  rows rather than maintained for every write. An applied migration's body changes only when
  its outcome — schema text, row contents, object order — stays identical: GRDB knows a
  migration by its name, and a catalog that applied it never runs it again. So a migration
  holds its SQL as literal text, never a Swift constant a later change could edit: an edited
  constant would build other indexes in a new catalog than in an upgraded one, and a partial
  index whose condition no longer matches its query fails that query at prepare
  (`INDEXED BY`); an edited constant in a trigger or a generated column would make a new
  catalog run other SQL than an upgraded one. `CatalogMigrationFreezeTests` runs every
  migration on an empty catalog and compares every schema object each builds — index, table,
  trigger and view, as `sqlite_master` stores its text — with the text frozen for it
  (`OtosTests/Fixtures/Catalog/migration-schema.json`, where a new migration adds its own
  entry), and prepares each partial index a query names against that query's predicate.
- **The open compacts a file a tenth free.** SQLite reuses a dropped table's pages but
  never returns them, and `VACUUM` cannot run inside a migration's transaction, so after the
  migrations the open rewrites the file (`CatalogStore.compactIfOwed`) when at least a tenth
  of its pages and 256 MB are free — v71 left 634 MB of the reference library's 2.8 GB free, 23.6 % — and says so
  (`Optimizing catalog…`, DES-121). It needs twice the used pages free above the free-space
  floor (a temporary copy, then the log, ADR 0027); without that room it is skipped, logged
  (`op=catalog.compaction phase=skipped reason=freeSpaceFloor`), and the next open asks again.
  The file's own free-page count decides it, so no flag records that it ran. Rejected: a
  `VACUUM` inside the migration (SQLite refuses it in a transaction); `auto_vacuum`
  (incremental vacuum moves pages on every commit and needs a rebuild to turn on); `VACUUM
  INTO` a new file and a rename (two copies of the catalog on disk and a file swap under
  open connections).
- **A migration's PR states its cost** — milliseconds and WAL bytes — measured on a generated
  catalog of the reference shape (about 167,000 assets, 2 GB: the research note's recipe), and
  what in its outcome needs that time when it is more than a second.
  `CatalogMigrationCostTests` measures it (`OTOS_SCALE_TEST=1 script/check.sh --only
  CatalogMigrationCostTests`): it generates that catalog (`ReferenceShapedCatalog`), puts it back
  to the schema before the newest migration (the statements that undo it, kept beside the
  test), runs the Store's own pass over the newest, and writes its milliseconds, the WAL it left and the file's size before and after to
  `build/migration-cost/reference.txt`. The reference catalog's file is fragmented on disk (its asset table
  1.2 % sequential), so a migration that reads a whole table there is slower than measured;
  the PR says so.

Rejected: building indexes after launch, off the open (a deferred-index mechanism). Otos's
reads name their indexes (`INDEXED BY`), so a read before the build would fail, or need a
second, slower text for every read that falls back to the 544 MB table while the index builds;
and the build holds the one writer for the same seconds, so a Like or a Move to Trash would
wait behind it with nothing on screen to say why. The wait is cheaper made once, measured,
and shown. Rejected: one foreign-key check after all pending migrations (GRDB offers none, and
enforcement as the statements run already covers what it would verify).

### macOS Scan Input

The filesystem scanner uses `FileManager` URL enumeration with this requested
resource-key set:

- `isRegularFileKey`
- `isDirectoryKey`
- `isSymbolicLinkKey`
- `isPackageKey`
- `nameKey`
- `creationDateKey`
- `contentModificationDateKey`
- `fileSizeKey`
- `contentTypeKey`

The initial enumeration options are `[.skipsPackageDescendants]`. This means the
scanner does not skip hidden files, subdirectory descendants, or mount points
through `FileManager.DirectoryEnumerationOptions`, but it does treat macOS
packages as file-like roots and does not descend into package contents.

Only regular files whose `contentTypeKey` conforms to `UTType.image` or
`UTType.movie` become `media_asset` rows. Other regular files are skipped during
scan observation and are not reconciliation failures. Nil `contentTypeKey` is
excluded. The scanner reads no bytes to decide eligibility; decodability and
enrichment unsupported outcomes are owned by later enrichment work.

Directories, symbolic links, and non-regular filesystem objects are scan traversal
or filtering inputs, not media asset rows. Package roots and package descendants are
not media asset rows in the catalog scan.

Skipped non-media regular files are summarized through debug JSONL diagnostics with
a per-scan count (`catalog.scan.skippedNonMedia`). A skipped non-media file is not a
filesystem scan failure.

Skipped package roots are recorded through debug JSONL diagnostics with the
package path and available content type identifier. A skipped package is not a
filesystem scan failure. This prevents app-owned document packages such as
Photos libraries from causing partial-root scan failures merely because their
private internals are inaccessible.

This ADR does not decide that all package contents are irrelevant to Otos.
Camera packages and compound video layouts can contain media that may be relevant
to a Lightroom-style app. Supporting those formats requires an explicit,
tested media-container import decision instead of accidental traversal of every
package directory.

If a requested resource value is unavailable for an observed regular file, the
corresponding nullable SQLite field is `NULL`. The app must not invent missing
filesystem facts.

### Identity And Reconciliation Contracts

The filesystem is the source of truth for whether a media file currently exists
inside a selected library root.

`library_root_id` refers to the selected library-root record that owns the
scanned root. This ADR does not define the library-root table, root identifier
format, root display name, or root restoration behavior. Those decisions belong
to the filesystem-access ADR or implementation spec.

`media_asset` identity is the pair `(library_root_id, relative_path)`. Otos does
not generate a separate media asset UUID in the initial catalog.

A filesystem scan is an idempotent reconciliation operation, not a durable
domain entity. The catalog has no `filesystem_scan` table and no durable scan
IDs.

For a completed scan of one library root:

- observed eligible regular-file paths are inserted or updated in `media_asset`
- existing `media_asset` rows for that root whose `relative_path` was not
  observed are deleted

The catalog does not retain first-seen, last-seen, missing-since, scan history,
or tombstone state. Move and rename behavior is out of scope; in this ADR, a
file that appears at a new root-relative path is a new row, and a file no longer
observed at its old root-relative path is deleted.

### Startup And Transient Scan Ownership

Initial database loading is one actor-owned operation. The first Store caller
creates one finite startup task; concurrent startup or mutation callers await
that same result. Loaded catalog state is applied exactly once, so an actor
reentrancy window cannot replace a mutation with an older database snapshot.

Database-restored roots that have not received their automatic launch scan are
tracked separately from whether loading has finished. A mutation may require the
catalog to load without consuming those pending scan requests. The later ordinary
app start drains the restored-root set exactly once. A root added after loading
is not in that set because the add operation queues its own immediate scan.

Each active scan has a process-local ownership lease consisting of normalized
`LibraryRootPath` plus the private SQLite `library_root.id` for that particular
stored root instance. Store validates both values before and after every awaited
database write and before accepting completion, cancellation, or failure. If a
root is removed and the same path is added again, the new row ID makes every
callback from the cancelled predecessor stale and harmless.

This lease is concurrency bookkeeping inside `CatalogStore`, not scan identity.
It is never persisted, exposed as domain state, or retained as history. Otos
still has no generated scan ID or durable scan entity.

### SQLite Schema

All date values are stored as `REAL` seconds since the Unix epoch in UTC, using
`Date.timeIntervalSince1970`.

#### `media_asset`

| Column | SQLite type | Null | Definition |
| --- | --- | --- | --- |
| `library_root_id` | `INTEGER` | no | SQLite rowid of the selected library-root record that owns the scanned root. It is a private foreign-key implementation detail, not library-root domain identity. |
| `relative_path` | `TEXT` | no | Root-relative file-system path string from the library root to the item, with no leading slash. It is derived by removing the scanned root URL's normalized, symlink-resolved file-system path plus one path separator from the observed file URL's normalized, symlink-resolved file-system path. This is not localized display text. |
| `name` | `TEXT` | yes | `URLResourceValues.name` from `NSURLNameKey`, when available. This is the filesystem resource name for the item, not localized display text. |
| `content_type_identifier` | `TEXT` | yes | `UTType.identifier` from `NSURLContentTypeKey`, when available. |
| `byte_size` | `INTEGER` | yes | File size in bytes from `URLResourceValues.fileSize`. |
| `created_at_unix` | `REAL` | yes | Creation date from `URLResourceValues.creationDate`, encoded as Unix seconds. |
| `content_modified_at_unix` | `REAL` | yes | Content modification date from `URLResourceValues.contentModificationDate`, encoded as Unix seconds. |

Constraints:

- `media_asset.library_root_id` references the library-root table's `id`.
- `(library_root_id, relative_path)` is the primary key.

Fields deliberately not stored by this ADR:

- `media_asset.id`
- durable `filesystem_scan` rows or scan IDs
- first-seen, last-seen, missing-since, or tombstone state
- `URLResourceValues.fileIdentifier`
- `URLResourceValues.fileContentIdentifier`
- `URLResourceValues.fileResourceIdentifier`
- `URLResourceValues.volumeIdentifier`
- absolute paths in `media_asset`
- localized names
- Finder tags, labels, comments, or quarantine information
- media metadata
- thumbnail status, paths, bytes, or generation state
- raw EXIF, XMP, QuickTime, ImageIO, AVFoundation, analysis, embedding, preview,
  render, or edit payloads

### Scan Update Cadence

During a filesystem scan, discovered asset changes are accumulated by the catalog
owner and flushed to SQLite on the background scan cadence when pending changes
exist. This is a time-based cadence, not a file-count threshold, with one exception:
a walk's first batch goes out as soon as it holds `CatalogScanner.firstBatchCount`
(256) files. A batch's write costs each of its rows (about 0.3 ms at the reference
library's schema), so a first batch of a whole cadence's files — 8,729 of a new 160,000-file
library — kept every row off the window for its 2.6 s write; 256 files are about a
window of tiles and are written in tens of milliseconds
(`docs/research/2026-11-17-a-new-library-at-the-reference-size.md`).

`CatalogProjection` publishes SwiftUI-visible background scan state on its
background publication cadence when pending view changes exist. Direct user
sidebar, sort, and filter intents can still wake a publication immediately. The
cadence is time-based, not a scanned-file threshold.

A pass reads, before it walks, what the catalog holds for its scope (`ScanBaseline`:
each settled row's filesystem facts as the upsert compares them, and each companion's)
on a background read lane. A row's facts are held as one SHA-256 of their bytes
(`ScanFactValues.digest`: each value with whether it is present and, for text, its
length), equal exactly when the facts are byte for byte. A whole root's baseline is held for
the walk's length, and the five strings a row held were 127 MB of a 160,000-row root's walk. Each batch is compared with it off the Store actor, and only
files whose row is missing or differs reach the writer; companions are written only when
the pass changed a media row or observed companions that differ. A pass over an
unchanged scope therefore takes no write transaction. Measured on the reference library
before this rule: six batches of a 16,924-file root that changed nothing held the writer
about 1.9 s in total, four statements per file inside each transaction. The baseline
decides only what may be skipped: deletion is still decided from the rows read at the
pass's end, a row awaiting presence or held in the Trash always writes when observed, and
the upsert's own `WHERE` still guards every write that does run.

If a SQLite flush takes longer than one tick, the next tick coalesces pending
changes. The catalog owner must not run overlapping SQLite writes for one
catalog.

At scan end, cancellation, or failure, the catalog owner performs one final
flush of pending observed-file changes. Deletion of unobserved existing rows
happens only after a completed scan of that library root, not after a cancelled
or failed scan.

### Change Journal

A launch does not walk a fixed library when the filesystem itself can say nothing under it
changed since the catalog last reflected it. Measured before this rule on the reference library:
every launch listed both libraries in full, 16,924 and 788 files, eight seconds of walk that
changed nothing, in the same first seconds as the first grid and People's first pass; the cloud
provider's File Provider extension, started with Otos, ran at 80–90 % CPU for minutes while the
walk asked it for listings and attributes.

The fact is the volume's FSEvents history (`FSEvents.h`). Each fixed library root stores one row
in `library_root_change_journal` (v75): the last event ID whose changes the catalog fully
reflects, the identity of the volume's event database it belongs to
(`FSEventsCopyUUIDForDevice`) and the root folder's inode. At launch the Store decides per root
(`JournalLaunchDecision`):

- the root cannot be read → walk (`reason=unreadable`);
- the volume has no FSEvents UUID, so keeps no history (FSEvents returns none where it
  keeps no persistent event store; the header names a read-only device) → watch from now,
  walk (`noHistory`), and never store a position;
- no stored position (the first launch after v75, or a root never walked) → walk
  (`firstWalk`);
- the UUID differs (events purged, disk erased, IDs wrapped: the header's own cases) → walk
  (`uuidChanged`);
- the root's inode differs (the folder was replaced) → walk (`rootChanged`);
- the stored ID is ahead of `FSEventsGetCurrentEventId()` → walk (`noHistory`);
- otherwise → the root's stream is created with `sinceWhen` = the stored ID and
  `kFSEventStreamCreateFlagFullHistory`, so no event after that ID is skipped by how the history
  is stored.

A walking root's stream starts at the event ID probed just before the walk, so every change
after the probe is either seen by the walk or delivered as an event. `FullHistory` delivers the
whole history chunk holding a stream's start ID, events before it among them (measured: a stream
started at `FSEventsGetCurrentEventId()` over a folder written three seconds earlier delivered
all 103 of its creation events, the folder's own first; without the flag, none,
`docs/research/2026-11-17-fsevents-change-journal.md`). An event at or before the start ID is
already reflected (behind the stored position, or behind the probe the walk started after), so
it is counted and dropped (`RootChangeJournal.reflects(eventID:)`, `op=catalog.journal
phase=historyDone alreadyReflected=N`); an ID of zero (`RootChanged`) names no position and is
never dropped. Without that, the history that made a newly added folder (its root's creation
event, which makes the whole root dirty) walked it a second time after its first walk. Replayed events go through
the same classification and dirt as live ones (`Running-App Filesystem Watching` below): a file
event reconciles that path, a directory or `MustScanSubDirs` event that subtree, and
`UserDropped`, `KernelDropped`, `EventIdsWrapped`, `RootChanged`, `Mount`, `Unmount`, root-path
`MustScanSubDirs` and any unknown shape the whole root (`reason=dropped|rootChanged|events`).
`kFSEventStreamEventFlagHistoryDone` ends the replay: a replay that delivered nothing logs
`op=catalog.scan phase=skip reason=noChanges directoriesRead=0 filesStatted=0 rowsWritten=0`, one
that delivered events `phase=replayed reason=events events=N`, and every walk's finish line
carries its `reason`, `directoriesRead` and `filesStatted`. One stream per root serves the
launch and the running app: the running-app watcher is this one.

A position is stored only when the journal can vouch for everything before it
(`RootChangeJournal.positionToStore`): the replay has ended; no batch, pass, dirt, queued or
running walk or namespace lease is left for the root; and nothing only a complete walk settles is
outstanding. That last fact is a revision counter (ADR 0032): queuing a walk, an event dropped
because the root was not armed or not reachable, and a file whose observation failed each owe a
walk; a walk that completed and could delete what it did not find settles what was owed when it
started. A walk overtaken by an event cannot delete (ARC-041), so it settles nothing: the event
is applied after it, no position is stored past it this session, and the next launch walks
again. The reconcile loop stores the position after it drains, in its own small write; a crash
between applying events and storing their position only replays them again. A launch whose
journal vouched starts the 24-hour integrity walk's clock as a completed walk does.

Which roots: fixed libraries only. Removable volumes and cameras keep their attach-time listing
(ADR 0013); an Immich account its sync stream (ADR 0046).

What the journal does not report, and does not need to: a provider's download or eviction of an
item changes only its `SF_DATALESS` flag and extended attributes, not the name, size or dates the
catalog stores, and locality is read on demand by `MaterializationCoordinator`. No walk is
needed for it.

Rejected:

- A time- or count-based skip ("walked within the last day", "same file count"): neither is a
  fact about the folder (ADR 0033).
- Keeping the launch walk and only making it cheaper (PR 1's no-write batches): the walk's
  listing and attribute reads are what ask the provider for work; skipping the writer leaves them.
- Reading the File Provider's own change API: Otos is not the domain's host app and the API
  covers only that provider; FSEvents covers every local volume the same way.
- One stream for every root with the lowest stored ID: a root would replay another's history,
  and its replay could not say when its own ended.
- Non-recursive reads of the folders an event names: with file-level events a folder event
  means the folder itself was created, removed or renamed, and its contents are new to the
  catalog; the subtree read (ARC-041) is what that needs.

Unproven: that FSEvents records every change a provider makes inside a File Provider domain
folder (the 2026-07-11 capture saw hydration-shaped events from the provider's process and one
hydration with no event; this session could not drive a provider). A provider change FSEvents
did not record would stay out of the catalog until the next walk: the root's next
`uuidChanged`/`rootChanged`/dropped fallback, or the 24-hour integrity walk of a long session.

Measured cost of v75 on a generated catalog of the reference shape (2,272,321,536 bytes, `CatalogMigrationCostTests` with `OTOS_SCALE_TEST=1`): 4 ms and 32,992 WAL bytes; the file's size is unchanged and its new table takes one 4,096-byte page.

### Running-App Filesystem Watching (V1)

While the app is running, `CatalogFilesystemWatcher` subscribes to macOS File
System Events with one stream per saved root, started from the root's journal position
("Change Journal") or from now, using file-level events
(`kFSEventStreamCreateFlagFileEvents`), `IgnoreSelf`, `WatchRoot` and `FullHistory`. `MarkSelf`
is not used (no consumer of `OwnEvent`). The watcher translates callbacks into
`Sendable` events and forwards them to `CatalogStore`; it never writes SQLite or
catalog memory. Provider hydration runs outside the Otos process, so `IgnoreSelf`
cannot identify those events. Each `CatalogStore` owns its own watcher instance
(`CatalogFilesystemWatcher.live()`): one stream, root list and handler per Store,
stopped by `stop()` or when the Store releases it. A process-wide watcher was
rejected: a second Store's `start` would redirect the first one's events and any
Store's `stop` would silence every other, which is exactly what parallel tests do.

`CatalogStore` maps each event path to exactly one library root, ignores events
until that root's first scan has completed ("arming"), and receives them through one
ordered stream. One pass per root acts on its events as they arrive; events that land
while the pass awaits join the root's batch and the same pass takes them next, so a
burst is coalesced by the work itself rather than by a quiet period
(`docs/research/2026-10-23-cadence-audit.md`). Each pass classifies its batch with
`FilesystemEventFlags` /
`FilesystemReconciler` into typed dirty scopes and merges them into one
process-local accumulator per root:

- supported regular-file events → `.file` (upsert or delete-if-missing);
- trustworthy descendant directory / `MustScanSubDirs` → `.subtree`;
- dropped, unknown, root-changed, symlink, unmappable, or root-path coverage →
  `.root`.

Coalescing rules: duplicate files merge conservatively; a subtree absorbs
descendant files/subtrees; `.root` clears every narrower scope. There is no
fixed path-count threshold that escalates to a full-root scan.

When no filesystem lease owns the root, Store drains the accumulator: file scopes
settle through `CatalogScannedFileReader` / the shared upsert-delete edge; subtree
scopes enumerate that descendant directory with the same scanner fact path and
delete only component-safe rows inside the boundary; root scopes use the existing
full-root scan proof. Dirt that arrives while a lease is active stays in the next
dirty generation — useful path/scope information is never discarded into an
unconditional `rescanAfterCurrentScan` for the common event path.
`rescanAfterCurrentScan` remains only for independently verified owners such as
reorganization.

Known-materialization suppression (ADR 0009 / research 2026-07-11) may drop
allowlisted hydration-shaped events for paths Otos has explicitly asked the
provider to materialize; unsafe membership/coverage shapes never suppress.

A Store-owned integrity scheduler marks a library root `.root` dirty once when
24 hours have elapsed since its last successful full-root reconciliation (add and
launch walks count, and so does a launch replay its journal vouched for). It does not duplicate work for active/pending/already-dirty
roots.

Watcher lifecycle is tied to saved roots: start after catalog load, add on
`addLibrary`, remove on `removeLibrary`, stop on `shutdown`. Availability
re-probing and offline-root watching policy are unchanged from ADR 0005.

### Media Eligibility At Scan

A regular file is eligible when `URLResourceValues.contentType` conforms to
`UTType.image` or `UTType.movie`. Shared policy lives in `MediaEligibility`.

Verified POC on a 21,922-file OneDrive library (`~/Desktop/OneDrive/Pictures`):
every extension mapped to one UTType; nil `contentTypeKey` was absent; 11 of
21,922 files (PDF and extensionless dynamic types) would be excluded by this rule.

Alternatives rejected for scan membership:

- Extension allowlist: duplicate policy surface and misses mis-typed files.
- UTType plus extension fallback: rejected; nil and unknown types are excluded.
- Byte sniffing or ImageIO/AVFoundation at scan: violates the no-byte-read scan
  contract for dataless cloud placeholders.
- Projection or UI-only filtering: leaves non-media rows in SQLite until manually
  reconciled away.

Decodability remains enrichment's job. A file with a correct UTType that cannot be
decoded is still cataloged until enrichment records an unsupported outcome.

## Consequences

The current catalog implementation has one durable SQLite catalog, one app-owned
Store actor, and one row per currently observed scanned media asset path. SQLite
is the per-asset working set; root runtime state is resident in Store, while
asset order, visible detail, metadata detail, and enrichment candidates are read
through Store-owned queries.

The schema contains only current filesystem facts for media assets. Metadata and
thumbnails cannot be implemented by filling in placeholder fields from this ADR;
they require a later spec or ADR with exact fields.

Completed scans reconcile each selected root to the filesystem's current state.
Rows observed during the scan are inserted or updated. Rows not observed after a
completed scan are deleted.

The selected pattern constrains implementation:

- no direct database calls from SwiftUI views
- no generated media asset UUID in the initial catalog
- no durable `filesystem_scan` table
- no first-seen, last-seen, missing-since, or tombstone columns
- no metadata or thumbnail columns in the initial catalog schema
- no absolute paths in `media_asset`
- no durable use of `fileIdentifier`, `fileContentIdentifier`,
  `fileResourceIdentifier`, or `volumeIdentifier`
- no main-actor filesystem traversal or database work
- no count-based scan flush threshold
- SQLite scan flushes on the background scan cadence when pending changes exist
- SwiftUI-visible background scan updates publish on Projection's background
  cadence when pending changes exist
- concurrent initial-load callers share one Store-owned startup task
- database-restored fixed libraries receive one automatic launch reconciliation: a
  replay of their change journal, or a walk when it cannot vouch
- scan callbacks must still own the same root path, private root-row instance,
  and process-local lease generation before changing durable or in-memory state

## Confirmation

- The Store as the one actor owner of GRDB, migrations and scan lifecycle (ARC-003):
  `CatalogStoreTests`, `CatalogStoreLifecycleRaceTests`, `CatalogStoreSchemaMigrationTests`,
  `ScanLeaseControllerTests`, `CatalogQueryGatewayTests`, `RootRegistryTests`.
- Root path identity (ARC-004): `CatalogStoreRootNormalizationTests`,
  `CatalogStoreRemovableSourceTests`.
- Scans as idempotent reconciliation with no durable scan state (ARC-009): `CatalogStoreTests`,
  `CatalogStoreLifecycleRaceTests`.
- One launch reconciliation per restored fixed library, by journal replay or walk (ARC-025):
  `CatalogStoreChangeJournalTests`, `CatalogFilesystemWatcherLiveTests`.
- Running-app watching by typed dirty scopes (ARC-041): `CatalogStoreFilesystemEventTests`,
  `FilesystemReconcilerTests`, `FilesystemEventFlagsTests`, `CatalogFilesystemWatcherLiveTests`.
- Scan-time media eligibility: `CatalogStoreMediaEligibilityTests`,
  `CatalogStoreTargetedEligibilityTests`.
- The bounded write-ahead log (ARC-063): `CatalogWALBoundTests`. Window reads never wait on a
  background read's connection (ARC-067): `CatalogReadLanesTests`, `StallReproductionTests`.
  Every connection waits on another's lock (ARC-072): `CatalogConnectionActivityTests`.
- Originals stay read-only (MED-001): `OriginalsReadOnlyTests`, and
  `script/guard-no-writes-into-media.sh` in `script/verify.sh`.
- Review rule: a new column, table or scan record needs a current requirement or ADR that names
  its use; the schema holds no placeholders.

## Retirement proof

No existing catalog implementation is being replaced.

Before implementation, prove there are no stale catalog paths by checking for:

- existing SQLite or persistence dependencies
- app-owned catalog stores
- media asset models
- scanner construction paths
- thumbnail or metadata persistence paths
- tests or fixtures that assume a different catalog model
- docs that describe a different implemented catalog behavior

Retiring SQLite and GRDB as the catalog takes a measured workload the Store cannot meet with
them (startup time, memory, interaction latency or write throughput) and a superseding ADR
that records the replacement's alternatives and trade-offs. Retiring path identity takes a
product decision on what file identity means across moves and renames.

## Reversal plan

If GRDB proves wrong, replace the persistence boundary behind the app-owned
catalog owner. Views and scanner workers should depend on Otos-owned catalog
interfaces and values, not GRDB types directly.

If the in-memory working set proves too large, measure startup time, memory, and
interaction latency before introducing paging or query-backed views.

If scan flushing proves too frequent or too sparse, change the cadence through a
new requirement or ADR update with measured evidence.

Durable scan history and scan IDs are out of scope because scans are idempotent
reconciliation operations, not product entities.
