# 0009. Enrichment Storage And Staleness

- Status: accepted
- Date: 2026-06-28

## Context and problem

Every cataloged image and video needs two derived products: a thumbnail for the
grid and parsed media metadata (EXIF and similar). Both require reading bytes,
which for the common case — media in cloud-synced folders stored as dataless
`SF_DATALESS` placeholders — forces materialization (a download). ADR 0008 owns
the materialization policy (the detector gate plus the permission to download in
the background); this ADR owns where the derived products live, how the catalog
decides a product is stale, and which owner produces them.

Two load-bearing facts about the architecture constrain the storage choice:

1. The catalog targets large libraries — anything added to hot `MediaAsset`
   detail rows or grid publication costs that much times the visible/query count.
2. `CatalogMediaGridState` is deliberately limited to identities plus a scalar
   detail-refresh generation (ARC-013/ARC-022). Image bytes and large nested
   metadata must never flow through that publication.

Verified facts feeding the decision: `MediaEligibility` already restricts the
catalog to `.image`/`.movie` files, so non-media is never a materialization
target; `FileMaterialization.status(of:)` is ~7 µs/file (measured);
Store-owned indexed enrichment-candidate queries keep scheduling out of UI
publication; Otos does not free downloaded bytes itself, and macOS evicts uploaded,
idle provider files under disk pressure (ADR 0008).

This decision supports requirements ENR-001 through ENR-014.

### MECE Decision Scope

This ADR owns:

- Thumbnails are files on disk; the catalog stores only the relative path. Size,
  format, and generator (256 px long edge, JPEG; for a still, drawn from the
  rendering that also makes its stored preview, ADR 0035; for a video, or a still the
  renderer cannot read, generated from QuickLook with icon fallback rejected — a
  definitive thumbnail-unavailable stamp when no real imagery can be produced). Generated files are staged until Store validates and
  stamps the result. The visible grid may hold a bounded decoded-thumbnail memory
  cache for synchronous repaint, but that cache is rendering state only, never
  catalog truth or durable overlay.
- The full parsed metadata is persisted in `asset_metadata` as queryable scalar
  columns plus `metadata_extra_json`, decoded on demand, and is **never resident**
  in grid publication.
- The only enrichment data fetched with visible `MediaTileDetail` rows: the
  thumbnail path, generated best kind, video duration seconds, and the rendering's
  `(size, mtime)` stamp. The canonical content hash remains outside
  `MediaTileDetail` and grid publication. Generated best date and format remain
  hot query/filter facts but are not tile display facts.
- Disjoint column ownership: the scan writes only fact columns, enrichment writes
  only enrichment columns including the canonical hash and its source signature,
  scan upserts preserve enrichment overlay, and a stale
  in-flight enrichment completion must revalidate the source signature in SQLite
  before it can stamp a row current.
- Staleness is per product: the metadata, the rendering (thumbnail and preview), the
  SHA-1 digest (ADR 0018) and a video's faces (ADR 0047) each record the
  `(size, mtime)` source signature they were made from, and each is stale on its own; a missing, malformed, or
  signature-mismatched hash is stale. mtime-only changes count. One read of a file
  makes every product its row owes.
- A video's faces that could not be read are not the read's failure: the other products of
  that read are written, and only the faces stay owed, paced on the retry ledger, or held for
  every video while the face model cannot be loaded (`EnrichmentOutcome.facesUnread`, ADR
  0047). Treating it as a transient read discarded the metadata, digest and thumbnail made
  from the same bytes and claimed the row again at once.
- A still the renderer cannot decode is a fact about the decoder, not the photo. Its
  rendering falls back to QuickLook's thumbnail and it is stamped with no faces, so
  it is not read again on every pass, and `undecodable_by` names the decoder that
  said so: Otos's decode revision and the macOS build
  (`ImageRenderer.decoderIdentity`), because Image I/O and `CIRAWFilter` ship with
  the OS. At launch a still another decoder could not read loses its rendering and
  faces stamps and is tried again (ENR-029). Without the decoder's name, a decoder
  that learned to read the still would never be asked: every Sony ARW was stored as
  faceless by a renderer that handed Image I/O untyped bytes
  (`docs/research/2026-11-11-arw-bytes-read-as-tiff.md`). Marking the still
  transient instead was rejected: it would retry on every pass and show the file as
  unreadable, blaming the file for the decoder.
- A video AVFoundation says it cannot decode follows the same rule: its format is not one
  AVFoundation recognises, its bytes do not parse, there is no decoder for them, there is
  no image at a sampled time, or it answers `unknown` over -12344, which every truncated AVI
  tried answers on every read (`VideoFaceReader.isUndecodable`, by domain and code, and for
  `unknown` by its underlying status). Its faces
  are stamped with none and `undecodable_by` names the frame reader's decoder, Otos's
  video revision and the macOS build (`VideoFaceReader.decoderIdentity`); at launch a video
  another decoder could not read loses its faces stamp and is read again (ENR-031). Each
  kind is judged by its own decoder, so a change to one never re-reads the other. Any other
  error, a failed decode among them, stays a failed read (`facesUnread`): the reference
  library answered a failed decode once for videos that then read cleanly, while 67
  videos each answered one of the verdict codes on every read, up to 33 reads in three days
  (`docs/research/2026-11-14-videos-avfoundation-cannot-decode.md`). Pacing alone left
  them read every 900 s and at every launch, each decoded or ranged again for nothing.
- Timestamp role facts are stored; SQLite's generated `best_capture_local` value
  supplies Date sort and enrichment priority. Video duration is a hot scalar
  because the tile surface needs it for every visible video; other metadata
  dimensions and details remain cold.
- Otos eagerly materializes the whole media library to enrich it (the enrichment
  application of ADR 0008's permission), accepting the disk growth macOS has not yet
  evicted, and never below the free-space floor (ADR 0027).
- The enrichment ownership split: `EnrichmentCoordinator` owns a bounded claim
  state machine and eight local enrichment workers; `MaterializationCoordinator`
  owns the one bounded physical-transfer scheduler shared by preview, device, and
  background demand. Store owns claim ordering and claims. Connected-source
  priority is applied at candidate/staging selection time, not through a durable
  second queue.

This ADR references, but does not own:

- The cloud materialization detector gate and the permission to download in the
  background, owned by ADR 0008.
- The SQLite catalog schema, Store query surface, and completed-scan
  reconciliation, owned by ADR 0002 and ADR 0010.
- The Projection publication model, owned by ADR 0005, Store-owned query
  architecture owned by ADR 0010, and descriptor/best-value query policy owned
  by ADR 0011.
- The narrow AppKit grid rendering boundary, owned by ADR 0006.
- Removable filesystem volume and MTP camera source identity, detach/forget
  lifecycle, temporary device staging, and All Media exclusion, owned by ADR 0013.

Adjacent decisions requiring separate ADRs or specs:

- A metadata inspector surface and the max-zoom "load the original" path
  (thumbnails serve up to their native size).
- Any durable thumbnail cache beyond the app-owned JPEG files, or any larger
  preview/original-rendering cache.
- Additional metadata indexes only if a future cross-asset feature proves them
  with measured query evidence.

## Decision drivers

- The catalog targets large libraries: anything added to hot `MediaAsset` detail rows or grid
  publication costs that much times the visible or query count.
- Grid publication carries identities and a scalar generation only (ARC-013, ARC-022); image
  bytes and large nested metadata never flow through it.
- Every cataloged image and video gets its products, even when that means downloading
  dataless originals, but never by an accidental read and never below the free-space floor.
- A fact change makes a product stale by itself, with no cancellation logic.
- Work is derived from Store truth rather than kept in a second, maintained state.

## Considered options

Where the derived products live and what is hot:

### Thumbnail files by path, cold queryable metadata, video duration hot (chosen)

- Good: image bytes stay out of the catalog and the publication; likely query fields stay
  indexable as scalar columns; every visible video has its duration without a join.
- Bad: thumbnail files have a lifecycle of their own, kept in step with the rows that name
  them; full metadata is decoded on demand for one asset at a time.
- Failure modes: a file can outlive every row that named it only when a change to the folder
  did not finish, and the derived-file reconciliation removes it.

### Video duration left only in `asset_metadata`

Keep `duration_seconds` only in the cold metadata companion row and join that row
when fetching visible tile details.

- Good:
  - Keeps the hot media row smaller by one nullable scalar.
  - Preserves a strict "all metadata is cold" rule.
- Bad:
  - Adds a metadata join to the visible tile detail path for a permanent video-tile
    surface.
  - Makes scrolling need cold metadata table access for every visible video.
- Failure modes: a future visible-detail query could accidentally pull more cold metadata into
  the grid path.

Rejected for the hot duration promotion. Duration is
small, scalar, and needed by every visible video; other metadata remains cold.

### Metadata inline on `MediaAsset` and resident

Store the parsed metadata as fields on `MediaAsset` (or a resident sparse dict)
so any feature can read it without a database hit.

- Good:
  - A future metadata sort/filter/inspector reads memory with no decode.
  - One representation, no JSON decode.
- Bad:
  - Rides the Projection background rebuild and deep `==`; at 1M assets the per-tick copy
    and compare cost is large even off-main.
  - Inline optionals cost their full slot whether nil or not (~480 B/asset ≈ 480 MB
    at 1M) for data nothing currently reads across assets.
- Failure modes: the cheap-grid invariant (ADR 0007/ARC-022) erodes; a cold enrichment sweep pegs
  the Projection actor.

Rejected: nothing reads full metadata across all assets today, so it must not be
resident in the grid path. Scalar columns keep likely query fields indexable, and
metadata detail JSON preserves long-tail fields for one-asset-at-a-time reads. If a
cross-asset metadata feature is ever built, that spec adds only the indexes or
resident structure it proves it needs.

### Thumbnails as SQLite BLOBs

Store thumbnail bytes in the catalog row instead of files.

- Good: one store; no separate file lifecycle to keep in sync with rows.
- Bad:
  - Bloats the database and risks thumbnail bytes riding hot detail rows or the
    publication path if a column is ever read broadly.
  - Files are simpler to write atomically and to delete on purge.
- Failure modes: image bytes leak into the Projection pipeline through a careless column read.

Rejected in favor of files-by-path, which keeps bytes entirely out of the catalog
and the publication.

The thumbnail file format:

### JPEG thumbnail files (chosen)

Write thumbnail files as JPEG.

- Good:
  - Opaque, 8-bit, broadly supported photo/video thumbnail format.
  - Avoids the HEIC Main 10/static failure path seen in the latest run.
  - Compact enough for durable backed-up overlay; the sampled failing MP4 thumbnail
    was 14 KB at quality 85.
- Bad: lossy and not alpha-preserving.
- Failure modes: transparent source images flatten to an opaque thumbnail. The current grid
  thumbnail is not an alpha-fidelity product.

Selected for `ThumbnailStore`.

### HEIC thumbnail files

Write thumbnail files as HEIC.

- Good:
  - Compact files.
  - Native Image I/O support on macOS.
- Bad:
  - The observed `bike_to_farmers_market.mp4` failure produced a valid-looking HEIC
    thumbnail that decoded as static after writing a 10-bit/HDR video-derived
    `CGImage` through Image I/O.
  - Correctness would require a careful 8-bit sRGB normalization step before every
    encode, keeping the app on the same format path that already failed.
- Failure modes: another high-bit-depth, HDR, or unusual color-layout input silently stores a
  corrupt thumbnail.

Rejected in favor of JPEG for the grid thumbnail product.

### PNG thumbnail files

Write thumbnail files as PNG.

- Good: lossless and robust for unusual input bit depth and color.
- Bad: larger than needed for 256 px grid thumbnails. The sampled Quick Look PNG for
  the failing MP4 was 182 KB, versus 14 KB for a JPEG quality-85 derivative.
- Failure modes: the durable overlay directory becomes much larger for no visible grid benefit.

Rejected in favor of JPEG.

How enrichment finds its work:

### Derive work from Store truth, with an in-memory walk cursor for derived products (chosen)

- Good: the catalog stays the one truth and no work state is stored; one drain is one walk
  that visits each row once.
- Bad: claimed rows sit in a small actor-local queue, and a process exit relies on Store
  lease expiry to recover them.
- Failure modes: a row made owed behind a walk's cursor waits for the walk the change that
  made it owed asks for.

### A maintained work backlog (partition sets or a cursor)

Keep an explicit `extractionPending`/`downloadPending` partition, or a cursor into
the catalog, instead of deriving work each pass.

- Good: O(1) "next unit" without scanning the snapshot.
- Bad: scale machinery before measurement says it is needed; the derive-it scan is
  sub-millisecond (ARC-037 context). A partition is a second source of truth that
  the coordinator's own batched writes would thrash; a cursor has position gaps and
  own-write feedback.
- Failure modes: the partition drifts from `needsEnrichment` truth; the cursor re-processes or
  skips after a rescan.

Rejected: a durable partition. Deriving work from Store truth is simpler and correct
(ARC-022 precedent for deriving over maintaining). The enrichment coordinator derives
its claims from Store truth and batches claimed rows into a small actor-local queue
after measurement showed writer-queue pressure from many tiny claim transactions. That
queue is not a maintained catalog partition: if the process exits, Store lease expiry
is the recovery path.

The cursorless derivation was measured too costly for the derived products at the
reference library (`docs/research/2026-11-16-stall-reproduction-baseline.md`):
the render signature, search embedding, text reading and description owners re-ran a
whole-library candidate query for every page of 8 to 128 — about 3,200 full scans to
drain 51,000 owed descriptions — and held the main pool's readers for 8 to 33 s. Those
owners now keep an **in-memory walk cursor** (`CandidateWalk`): one drain is one walk,
each row visited once, and a request made during a walk (ADR 0032 rule 2) restarts a
newest-first walk from the top at its next page. The cursor is still not stored state:
it lives only for one walk, the catalog stays the one truth, and a row made owed behind
it is found by the walk the change that made it owed asks for. Each walk reads an index
that holds what it compares (v65): a derived table's `(key, source)`, the asset columns
each product's stamp is built from in the newest-first order, or a partial index of exactly
the owed rows where what is owed is one table's fact (render signatures, an account's source
images). Enrichment claiming keeps its partial indexes and stays cursorless; the products and
library claim indexes hold only rows no source lists, the only rows those claims take in the
background.

Rejected with the walk cursor (`docs/research/2026-11-16-plan-0116-due-diligence.md`, P2):

- **A trigger-maintained ledger of owed work.** It stayed correct in 8,000 random operations,
  but it needs 28 triggers (280 KB of SQL) that copy every predicate's inputs, raises an
  enrichment flush from 34–43 ms to up to 157 ms, and holds the writer up to 4.7 s on a
  language switch. Revision constants live in code and root availability is not in SQL, so a
  ledger cannot hold the whole predicate. Covering indexes and a walk cut a cold count of
  what is owed from 437k–645k pages to 20k–26k, with no new state.
- **A per-root path cursor for the newest-first walks.** A keyset over
  `root IN (…) AND (root, path) > (?, ?)` seeks only on the root, and a path order loses
  newest capture first (ENR-027, ENR-032).

## Decision

1. **Thumbnails are files; the catalog stores the path.** `ThumbnailStore` writes
   a staged 256 px long-edge JPEG under
   `Application Support/<bundleID>/Thumbnails/`, named for a deterministic final
   hash of `(library_root_id, relative_path)` — an opaque storage key, not asset
   identity. `CatalogStore.applyEnrichmentBatch` promotes the staged file to that
   final name only after SQLite source-signature validation passes; stale or
   deleted results discard their staged file and cannot overwrite the previous
   final thumbnail. The final promotion is atomic (replace or move) so a tile
   never reads a half-written file during a re-enrichment overwrite. A still's
   thumbnail and preview come from one `ImageRenderer` development (ADR 0035), and
   the preview is staged, promoted, superseded and purged with the thumbnail. For a
   video, or a still the renderer cannot read, QuickLook
   generates the image from real imagery only (`.thumbnail` /
   `.lowQualityThumbnail`); the generic `.icon` fallback is rejected. A
   generation failure is a definitive thumbnail-unavailable outcome: enrichment
   still stamps the asset (no retry until the file changes) and the grid shows
   a broken-media placeholder. The catalog stores `thumbnail_path` (NULL when
   unavailable). 256 px is a true grid thumbnail;
   the max-zoom path that loads originals is a separate future decision.

   The no-blank grid invariant (APP-015) is owned by `TileContentStore`: it is the
   sole decoded-image owner for the grid, keyed by asset identity and image-
   content key (`thumbnail_path`, source size, and source mtime seconds),
   holding the visible tiles and, off screen, the most recently used sixteen
   screens of them (ADR 0006, "What the tile store keeps"), its decoded images
   cost-capped (default 256 MB) with pin-aware LRU image eviction. Visible IDs
   are pinned so a painted thumbnail cannot disappear under either bound.
   Unpinned tiles may be dropped and read and decoded again on rebind. The store is never
   persisted, never used to answer catalog truth, and a re-enrichment that
   advances the image key keeps any prior painted image until the newer decode
   lands.

2. **The full metadata is on-demand scalar-plus-JSON, never resident in grid
   publication.** Enrichment writes the parsed `AssetMetadata` into an
   `asset_metadata` companion row. Common query fields are scalar columns; long-tail
   fields are preserved in `metadata_extra_json`. `fetchCatalog` loads roots and
   counts only; visible tile detail reads fetch only thumbnail path, generated best
   kind, duration, and source stamps. Full metadata is loaded only on demand, one
   asset at a time, for future inspector/query surfaces. Holding the full nested
   result inline on `MediaAsset` would ride the Projection publication path and
   cost memory whether fields are nil or not.

   The permanent exception is `duration_seconds`: enrichment writes it both to the
   cold metadata row and to nullable `media_asset.duration_seconds`. The tile uses
   that scalar to show video duration for every visible video. Keeping duration hot
   avoids a per-viewport metadata join while still leaving pixel dimensions,
   frame-rate, codecs, camera fields, locations, and full metadata JSON cold.

3. **Enrichment schema changes remain additive.** Catalog migrations are owned by
   `CatalogStorePersistence`; a future or unrecognized schema refuses to open
   without erasing the database or purging thumbnails. Originals are untouched,
   and supported additive changes preserve existing overlay until ordinary
   signature validation or re-enrichment rebuilds it.

4. **Timestamp role facts and video duration are stored as hot query/display facts.**
   Enrichment writes timestamp role facts (original, QuickTime creation,
   digitized, and GPS) instead of a pre-resolved winner. SQLite's
   `best_capture_local` generated column (ADR 0039) ranks those role facts ahead of
   filesystem creation and modification dates, so Date sort and enrichment
   priority read the same best value without keeping full metadata resident. The
   metadata detail row still preserves all date roles, and the generated best date
   remains nil only when nothing is known. Grid tiles do not render this date.
   Enrichment also writes `duration_seconds` into the hot row for videos, using
   NULL for images and duration-less videos. Duration is not part of staleness,
   sorting, or image thumbnail identity; it is only a visible tile badge fact.

5. **Disjoint column ownership; scan upserts preserve overlay.** The scan upsert
   writes only scan fact columns; enrichment writes only `asset_metadata`,
   timestamp role facts, enriched kind/format, `duration_seconds`,
   `thumbnail_path`, `preview_path`, the canonical hash, and the three `(size, mtime)`
   stamps. A re-scan never clobbers
   metadata, duration, or the thumbnail within one record. An enrichment
   completion revalidates its source `(size, mtime)` in SQLite before writing and
   before promoting its staged thumbnail; stale overlay may remain visible as the
   best-known data, but stale work cannot mark a changed source current or replace
   the prior thumbnail file.

6. **Staleness is the `(size, mtime)` source signature, one per product.** Three
   stamps name the bytes each product was made from: `metadata_source_size`/`mtime`
   (metadata, kind, format, capture wall), `rendered_source_size`/`mtime` (the
   thumbnail and preview, made from one development, ADR 0035), and
   `content_hash_source_size`/`mtime` (the digest). Each product is stale when its
   stamp is absent or differs from the asset's current `(byteSize,
   contentModifiedAt-in-seconds)`; it depends only on the signature, never on whether
   products exist, so a definitive-but-empty outcome (unsupported file, icon-only
   thumbnail) still stamps and is not retried.

   A claim covers every stale product of its row (`EnrichmentScope`, decided by the
   Store), so one read — or one download of a cloud-only original — makes all of them,
   and a result carries only the products its scope covered: the Store writes each
   with its own stamp and leaves the rest. A card is claimed for metadata first, then
   for its renderings and digests (ADR 0018). A thumbnail that is not a rendering —
   QuickLook's in a card's metadata pass, a camera's embedded preview — is written
   without a stamp, as a provisional thumbnail. An edit clears only the rendering stamp
   (ADR 0036). The old single stamp certified metadata and rendering together, so
   import readiness waited on the rendering and import reuse was all or nothing;
   migration `v13_product_stamps` split it (`docs/research/2026-10-31-card-readiness-products.md`). mtime-only changes
   count, because a real edit can leave the size constant. The always-firing scan-
   completion notification (ARC-038 suppresses only the per-batch projection wake,
   not the scan-lifecycle wake) lets the coordinator re-evaluate staleness after
   every rescan. Stamps are stored as integer seconds to avoid floating-point
   epsilon in equality. There is no stored `is_stale` flag.

   A metadata reader fix is not a staleness signal: making a lower
   `MediaMetadataReader.extractionRevision` stale here would download every cloud-only
   row. `MetadataRefresher` re-reads such rows from local bytes instead (ADR 0039). The
   one earlier hand-written backfill, `v5_heif_orientation_reread`, predates the revision.

7. **Eager full-library materialization.** Otos submits every dataless media file
   that owes a product other than its digest (§12) for background materialization after
   local enrichment drains, accepting the local
   disk growth macOS has not yet evicted. A download that would take the volume below
   the free-space floor is not started: `MaterializationCoordinator` reads capacity
   off the actor for background- and device-priority work, returns
   `insufficientLocalSpace`, and the schedule holds the cloud row, with its claim, and
   offers it again after `spaceRecheck` (60 s, `time: poll` — macOS reports no free-space
   change at an app-defined threshold). A held row is not outstanding, so it holds back
   neither a local row nor a device seed. Interactive and command work does not wait for
   the floor. The catalog is already media-only, so non-media is never downloaded.

8. **Separate enrichment and materialization owners.** `EnrichmentCoordinator`
   owns cursorless catalog claims, a bounded 32-identity ready-enrichment window per root,
   separate materialization demands and in-flight IDs, pending-apply claims,
   readiness retry state, eight local byte-reading workers, the `freshly` handoff,
   and batched writes. Ready capacity, physical-transfer capacity, and SQLite
   claim ownership are independent: a dataless claim becomes a bounded
   materialization demand without occupying a ready slot, and a completed result
   releases ready capacity while retaining its Store claim until apply; the apply's
   own transaction releases it, so the change notification that write sends never
   finds the row still claimed. The coordinator subscribes to Store changes before
   its first pass, so no notification its own work causes goes unheard. It does
   not schedule physical provider transfers. `MaterializationCoordinator` is the
   sole owner of deliberate transfers requested by preview, device staging, or
   enrichment. Readiness admission is routed through an injectable
   `EnrichmentReadinessChecking` boundary; unknown provider status is retried by
   an owned signal rather than treated as ready.

   Producer flow control and physical admission are deliberately separate.
   The materializer alone owns transfer capacity and decides what physically starts;
   the hand-off bounds only how many of enrichment's requests wait in it. A root may
   have as many waiting as the materializer has slots (16), so every slot it could start
   has work whichever requests its caps hold back, and the whole hand-off twice that
   (32). Every visible row's request is handed off beyond both bounds. The bounded
   hand-off prevents a 25,000-placeholder library from becoming 25,000 suspended
   tasks, continuations, and claims. A hand-off that also counted capacity, five per
   root, let four background videos hold four of a root's five places, two of them
   only waiting for the large-video cap, while the photos on screen went one at a
   time (research 2026-11-28, `docs/research/2026-11-28-on-screen-download-scheduling.md`).

   Materialization priority is interactive, then device, then background. A single
   owned supervisor is the only dispatcher; request registration only mutates
   bounded per-identity state and wakes it. Pending or effectively active
   interactive work prevents new lower-priority dispatch. Same-identity demand
   promotes queued work or joins an in-flight transfer, and effective priority is
   derived from current waiters so cancellation cannot leave a stale barrier.
   Global admission is
   16 transfers and 2 GiB logical bytes, one slot reserved from background work, four
   active background transfers per root, and one large video (at least 256 MiB) at a
   time for the backlog. Unknown size counts as 4 MiB; an oversized request may run
   alone.

   **The screen's downloads.** A background request of a row on screen (the window's
   viewport, `showOnScreen`) is work a person is looking at. The materializer offers
   those first, in screen order, choosing at each admission against the screen as it is
   then, so a scroll never leaves the new screen behind the rows it passed (late binding).
   No background cap holds them: not the root's four, not the backlog's large video, not
   the background room; they keep the reserved interactive slot, the byte budget, the
   free-space floor, the breaker and one large video of their own. While the screen has a
   download pending or running, the backlog starts nothing beyond the one transfer it
   keeps, because every request issued to the provider joins a queue Otos can neither
   reorder nor cancel, which the screen's next request waits behind (a still asked after
   32 others took 6.0 s against 0.9 s alone). The one it keeps means a screen download
   the provider never answers cannot stop the backlog for good. A transfer whose row
   leaves the screen counts as the backlog's from the next admission on: it keeps
   running, since nothing stops the provider's transfer, and holds a background slot of
   its root. Rejected: exempting the screen's downloads from the caps without gating the
   backlog, which still leaves the screen behind everything already issued; reserving a
   fixed number of slots for the screen, which protects its place but not its wait; and
   cancelling background work to make room, which no API offers.

   Apple's public `startDownloadingUbiquitousItem` API has no priority or reorder
   parameter. Otos cannot promise to reorder an already-issued provider request;
   it stops lower-priority admission and bounds pre-existing same-root contention
   instead of cancelling work the provider may already be performing.

   That API also reports nothing about a download's end, and the ubiquitous status keys
   are unreliable for third-party providers, so a transfer someone waits on — interactive
   priority: the loupe, an edit, a copy — is one coordinated read instead
   (`FileMaterialization.coordinatedRead`, on a thread of its own that its coordinator never
   leaves): it downloads the file before its accessor runs or fails with the provider's
   error, and the last waiter leaving stops waiting at once, while the read's thread ends
   when the provider answers, as the provider's download goes on either way. Background, device and command
   transfers keep the request and the arrival watch, which hold no thread per transfer
   (`docs/research/2026-11-26-copy-paste-and-cloud-originals.md`).

   Enrichment remains cursorless. Store claims priority rows through
   `priorityEnrichmentCandidates(_:)` and background rows through
   `enrichmentCandidates(limit:room:videoFaces:)`. Priority rows are the viewport and the `freshly`
   hand-off, and each pass claims them first, before queued work is drained and
   outside the 32-identity window. The window bounds look-ahead, and a row on screen
   is not look-ahead: a window full of slow background claims would otherwise make a
   visible row wait behind every one of them, because a freed slot drains the queue
   before it claims. The priority list's own length is the bound. Among background
   rows, available connected/removable roots precede fixed roots, then capture date and
   stable path break ties. The fixed roots share what the removable ones leave of a
   claim: a share each, then the room a root did not fill to the others in turn.

   **A connected card or camera is claimed in the same step**, before queued work is drained,
   into its own window, and its rows that owe metadata are queued ahead of `freshly`. Since a
   freed slot drains the queue before it claims, a library whose downloads kept landing filled
   every freed slot from the priority list, and no pass reached the claim that puts removable
   roots first: on the test Mac (2026-12-18) four RAW files of a ten-item card waited 170 s
   for a claim and were then read in milliseconds.

   **The byte budget asks what is being read, not what would fit**
   (`EnrichmentAdmissionPolicy`). Eight workers share 1 GiB, and a background row starts while
   the bytes being read are under it, whatever its own size. Asked to fit, a file larger than
   the budget could start only with nothing in flight, which a backlog that refills each freed
   worker never gives: on that card a 1.1 GB video was held for over seven minutes, until the
   log was read, while library RAW files were rendered past it, and its import with it. The
   budget is passed by one file at most. A read is charged for what it reads: a rendering or
   a digest reads the whole file, and metadata and frames read ranges of it (that card's
   268 MB video took 107 ms), so they are charged at most 4 MiB. Rejected: reserving the
   workers for the oldest held row, which idles them while the longest render finishes; and a
   larger budget, which only moves the size that starves.

   **RAWs to develop take at most three workers, and a claim window of their own**
   (`EnrichmentAdmissionPolicy.rawDevelopCap`, `EnrichmentClaimRoom.claimedRAWs`). The render
   lane develops one RAW at a time and puts every RAW being converted first (ADR 0089), so a
   worker given a RAW holds it until the lane comes round. Importing 36 RAWs with conversion
   (2026-12-31), eight RAWs waited 82–95 s each in the eight workers, nothing else finished for
   over three minutes, and every conversion that landed stayed without a thumbnail, though one
   takes 0.3 s. Three keep the lane fed, one developing while two read their bytes and Auto. The
   cap holds on screen too: a fourth RAW would only wait elsewhere. Claimed into the root's own
   window, 32 waiting RAWs would keep every other row of the library from being claimed, so they
   fill a second window, and once it is full the claim steps over RAWs in the same index (14 ms
   over 50,000 generated ones). Rejected: a lane that runs more develops at once, which would
   multiply the memory a develop holds (ADR 0089); and more workers, which the next import's
   RAWs fill.

   **Each root has a claim window of its own** (`EnrichmentClaimRoom`). A claimed row
   whose download cannot start keeps its claim and its place in its root's window (the
   held state below), so a window shared by every root fills with the root that waits longest.
   On the test Mac (2026-11-26) a launch under memory pressure claimed 37 cloud-only
   OneDrive videos whose downloads the machine held (`reason=machineHeld`); a card
   inserted nine seconds later found the window full, and every pass after it claimed
   nothing (`limit=0`): the card's 147 rows on screen were read through the priority
   path and its other 317 never, so its import waited on their dates with Import
   disabled, and the Immich account, read in ranges, was starved the same way. A share
   per claim cannot prevent this, since the held rows were claimed by earlier claims. Per
   root, a root whose rows wait holds only its own room, and the bound on what the
   coordinator holds is a window per root plus the shared hand-off. Rejected: counting
   only ready work against the window, since the Store cannot tell a cloud-only row from
   a local one, so every pass would claim another window of rows to hold until a
   cloud-only library was held whole; giving a removable root's work the slots of
   unstarted fixed-root claims, which needs a probe claim each pass, re-claims the rows
   it gives back, and leaves one fixed root starving another; and giving back the claims
   of downloads the machine holds, which is one cause of a wait among several (the
   floor, a full hand-off, an outage) and re-claims them the next pass. MTP staging submits device-priority work, with stills
   before videos, then capture date and path. No durable materialization queue or
   status column exists.

   A root enrichment may read is one the Store currently offers
   (`RootRuntimeState.isEnrichable`): available, not quiesced for eject, and not a
   card being imported. While an import copies from a `.removableVolume` source, the
   Store offers nothing there and releases the claims it handed out, and each pass
   drops queued work on any root it no longer offers. Work already reading finishes.
   Card reads during the copy would compete with the copier for the card reader, and
   import settlement reuses the overlay the card already has (§9), so enriching the
   card then only slows the import. A camera keeps enriching, because import copies
   its enrichment staging (ARC-049).

   `MaterializationCoordinator` brackets each coalesced physical transfer with one
   Store known-materialization begin/end pair. Only measured regular-file hydration
   event shapes suppress; structural and dropped-event shapes always reconcile.
   The active window covers the 120-second timeout plus measured event lag and the
   existing post-success grace.

   Dataless discovery retains its claim for as long as the materializer waits: a claim
   is a process fact with no expiry, held until its owner releases it or the process
   ends, and loading the catalog clears every claim the last process left. Success
   releases the old claim and returns the
   identity through `freshly` and clears any pacing ledger entry for it. Cancellation
   (an in-flight transfer torn down by something other than shutdown — a per-root
   drain, for example) releases the claim without consuming a retry attempt: it is
   not a signal about the provider's ability to materialize the asset. Ordinary
   background failure retries in-window through a capped exponential schedule
   (`[15, 60, 300, 900]` seconds); once that schedule is exhausted the row leaves the
   root's 32-item working window and is held, with its claim, for `ledgerPacing` (900 s,
   `time: backoff`), then starts a fresh set of retries. A claimed row the hand-off has no
   slot for is held the same way, with no deadline, and handed off when a slot frees.
   **The blocked state is the schedule's, not rediscovered by the Store**: a
   row held by a full hand-off, the free-space floor or a failing download was claimed,
   found blocked and given back on every pass — on the test Mac, hundreds of
   `claimedEnrichmentCandidates` write transactions a session, with writer waits up to
   1.1 s behind them, while nothing was imported. A held row keeps its claim, so the Store
   never offers it again until it is handed off, and a background claim that found nothing
   is not asked again until a Store change or a claim the coordinator gave back moves its
   inputs (`claimInputsRevision`): an empty claim is still a write transaction, and an
   idle coordinator writes nothing (`BackgroundOwnersIdleTests`). A row whose source sends
   the original only for the user's work, its ranges not served now, a ranged read its
   server did not answer, and a video whose faces could not be read are paced through a
   small process-local ledger (identity → earliest reclaim time, attempt count, and the
   `sourceSize` fragment of its `(size, mtime)` source signature), consulted when Store
   offers a claim: a candidate whose earliest-reclaim time has not arrived is paced unless
   its recorded source size no longer matches, which resets pacing immediately. **A paced
   row keeps its claim, held by the ledger** (`EnrichmentSchedule.holdPacedClaims`), for
   the reason a held demand does: given back, the Store offered it first again, and every
   pass — one per completion — claimed it and released it. On the test Mac (2026-11-18,
   a session that walked an Immich account's backlog) 22 paced rows were claimed and
   released at each of about 1,700 passes: 4,336 `claimedEnrichmentCandidates` and 2,674
   `releaseEnrichmentClaims` write transactions, 34 s of the writer. The hold ends when the
   pacing passes (the ledger's deadline is the coordinator's wake, `time: backoff`), when a
   `.membership` change names the row or names none (its source may differ, which the
   ledger compares at the next claim), or when its root is no longer offered; shutdown gives
   it back and the next launch clears it. A held paced row takes no place in the claim
   window. Each entry records why it paces (`RetryLedgerEntry.cause`: the server did not answer,
   the source sends the original only when opened, or the video's faces were unread), and
   the rows it paces are reported by that cause (`op=owners.trouble`, ADR 0058). The ledger holds no work
   payload and resets on success, source-signature change, or process restart (it is
   in-memory only). Device staging retries remain capped at
   3 in-window attempts (unbounded for the `insufficientLocalSpace` waiting condition)
   and never enter the ledger, since staged device seeds hold no Store claim.

   Shutdown stops new work, cancels enrichment's materializer waiters promptly, drains
   owned workers, and releases every remaining claim before the materializer itself
   shuts down. Root drain (eject) drops work claimed but not started under the root,
   cancels the reads this coordinator started there, and waits, with no time limit,
   until they have ended. A develop still queued on the render lane is withdrawn: RAW
   conversions go first there (ADR 0089), so waiting its turn held an eject for as long
   as a whole import's conversions. A develop that began is waited for. A cancelled
   read's result is no fact about its file, so it is dropped and the row stays owed. A download it handed to the shared materializer counts as running until
   its result comes back, so the drain needs no separate query of the shared
   coordinator, and an unrelated interactive preview request under the same root
   from another consumer never stalls an eject. `FileMaterialization` remains
   the one-URL mechanism: it checks `SF_DATALESS`, requests asynchronously, waits on
   the file's vnode attribute changes without reading bytes, and re-requests once per
   second inside the same timeout because the provider acknowledges nothing.

   Admission diagnostics are aggregate scheduler states. Rejections are counted by
   reason after a full pass and logged only when that state changes, followed by one
   unblocked transition. No candidate is logged again on every wake. Pending or
   effectively active interactive demand that defers device/background work is a
   truthful blocked state, not a silent no-op: it is recorded and reported, and the
   diagnostic does not clear to unblocked while that demand still holds. Enrichment
   writes remain one timed transaction and one detail notification per batch.

9. **Import settles each product separately and never waits for one.** Settlement takes
   each of the source row's products whose stamp names the size and mtime the import
   copied (the copy is the source file, byte for byte, the same freshness rule every row
   answers to), and, failing a rendering, the source's thumbnail as a provisional one. The
   digest is the one the import computed from the staged copy. Reuse needs no source
   digest: a card's own digest pass may not have run yet (ADR 0018), and where it has,
   the copy was verified against it. Derived images are copied into separately staged
   destination files and promoted through the same atomic path ordinary enrichment uses.
   Nothing is rendered or read during the import: a card renders its rows while it waits
   for Import to be pressed, and a copy that settles still owing a product is offered to
   enrichment before every other background row (`localBytesAwaitingProducts`), because its
   bytes are local now and a cloud-synced library may evict it once uploaded. Source and
   destination overlay lifecycles are independent, and repeated journal recovery is
   idempotent.

10. **Import publication and enrichment gates are durable safety boundaries.** The
    executor persists a complete `.readyToPublish` record (including the staging
    digest and destination mtime) before exclusive publication, then persists
    `.publishedPendingSettlement` after the rename and before settlement or source
    deletion. Journal update/delete operations fail when they affect zero rows.
    Recovery never trusts a final pathname alone: final-plus-staging and exclusive
    destination races are foreign, while a final-only occupant must match journaled
    size, integer-second mtime, and SHA-1 after a live materialization check immediately
    before hashing. Dataless or unknown recovery files retain their journal and use
    the shared `MaterializationCoordinator` for deliberate materialization. Ordinary
    enrichment repeats the same live gate immediately before hash, metadata, and
    thumbnail byte phases. Readiness is never persisted as catalog truth.

11. **The enrichment claim queries pin their partial index with `INDEXED BY`, and
    this is deliberate, measured policy, not an unexamined default.** Both claim
    queries (`EnrichmentClaimGateway.rootEnrichmentClaimQuery`/
    `globalEnrichmentClaimQuery`) name their partial index explicitly rather than
    letting the planner choose freely. Measured 2026-08-03 against a read-only copy
    of the live catalog (28,392 assets): for the single-root
    claim query, the planner already chooses the matching partial index
    unprompted — `INDEXED BY` changes nothing there. For the **global** (multi-root)
    claim query, removing the hint made the planner instead choose the primary-key
    autoindex plus a temporary B-tree sort, measured at **0.337 s** versus **0.005 s**
    with the hint for the same query against 3 roots (~27,000 combined assets) —
    roughly 68× slower. `INDEXED BY` converts that planner *preference* into a hard
    *build-time* dependency (a mismatched predicate fails to prepare rather than
    silently degrading), which is exactly why the v12/v13 migration bodies that
    create these indexes are frozen: the hint's safety only holds if the
    index text a shipped catalog actually has is provably implied by the predicate
    the query builds today.

12. **A row owing only its digest is downloaded for it, like any other owed product.**
    Decided 2026-11-21, reversing the hold the coordinator
    decided on 2026-11-17: every photo is to be checked for duplicates, not only the ones
    some other work happened to download. A dataless row of a folder library that owes only
    its digest is routed as every dataless row is: a background materialization demand
    through `MaterializationCoordinator`, under the free-space floor (`FreeSpaceFloor`,
    ADR 0027) and the background room's holds on memory pressure, heat and Low Power Mode
    (ADR 0057), and its digest is read from the downloaded copy. Otos frees nothing it
    downloads to enrich; macOS evicts uploaded, idle provider files under disk pressure (§7).

    Cost, measured when the hold was built (the reference catalog and the installed app's
    log, 2026-11-17, `docs/research/2026-11-16-idle-disk-read-attribution.md`,
    `docs/research/2026-11-17-background-load-attribution.md`): 3,219 library files whose
    rendering, faces and metadata were current owed only their digest (153 GB: 417 videos
    105 GB, 1,142 RAW 41 GB, 1,660 images 7 GB), each downloaded a second time to be hashed,
    13–21 GB in each ten-minute session, with the provider's process at 80–90 % CPU and the
    machine at the memory-pressure warning. On 2026-11-21, 2,999 rows (149 GB) were held. The
    machine's conditions now pause that work (ADR 0057), which they did not then; the downloads
    were chosen over the load.

    Rejected:
    - *The hold for local bytes* (2026-11-17 to 2026-11-21): an exact copy among cloud-only
      files was found only once both copies were local for another reason, so Duplicates and
      the one-copy rule missed copies indefinitely, and the Activity surface showed thousands
      of rows waiting on nothing Otos would do.
    - *A setting to choose*: a performance knob over a product fact that is decided.
    - *A hash the provider exposes without a download*: a placeholder lists only
      `com.apple.FinderInfo` as an extended attribute (one of the reference library's dataless
      files, names only, 2026-11-17), and File Provider items expose an opaque content version,
      not a digest. No same-algorithm (SHA-1) hash is readable locally; a provider's web API
      is a network source Otos does not use for libraries.

### Capture Timestamps: One Stored Truth, Two Projections

`AssetMetadata.timestamps` — the `CaptureTimestampRecord` array persisted in
`metadata_extra_json` — is the single stored capture-timestamp truth. Every date
column is a *projection* of it, derived where it is written:

- `CaptureWallClock.select(from:)` → `capture_wall_compact` / `capture_wall_precision`,
  the naming fact (ENR-012): the library's `captureWallClock`, which takes local-authority
  times only.
- `CaptureTimestamps(records:).captureInstant` → `capture_instant_unix`, the library's capture
  instant (`CaptureTimestamps.instantPrecedence`). `best_capture_local` orders by the
  capture wall and, where a file has none, reads this instant (else the file's dates) in
  the zone Otos assumed for it (ENR-003, ADR 0039).

`EnrichmentResult` previously carried a second copy of those four instants as
`EnrichmentTimestampFacts`, and `ReusableEnrichmentOverlay` carried them again
alongside the same records. Production could not diverge — both halves derived
from one upstream `CaptureTimestamps` — but nothing *kept* them in agreement, and
any constructed value was free to contradict itself. Fixtures did: one asserted
best-date ordering from an absolute fact while its records said the asset had no
timestamps at all, and another paired a record with `instant: nil` against a fact
claiming a specific instant. Both states are unreachable through the enricher.

Roles are named by `CaptureTimestampRole`, shared by the producer and both
projections. `CaptureTimestampRecord.role` stays a `String` so persisted JSON can
decode a role this build does not know rather than failing.

Import overlay reuse clones the records and re-derives both projections at the
destination, rather than copying the source row's already-projected columns.
`fetchReusableEnrichmentOverlay` already required `metadata_extra_json` to be
present, and ENR-012's own migration already backfills the capture wall from that
JSON, so deriving the ordering columns from the same place is the existing
storage contract rather than a new dependency.

## Consequences

- The grid gains thumbnails and video duration badges while publication stays
  identity-plus-generation only; visible tile detail reads fetch only
  `thumbnailPath`, generated best kind, duration, and stamps for visible IDs. Full
  metadata stays out of grid memory.
- The grid can synchronously repaint decoded thumbnails already seen in the current
  process without making decoded image memory a source of truth. The decoded-image
  cache is a fixed count/cost LRU, so entries age out only when those limits are
  exceeded; it does not currently observe OS memory-pressure notifications. After an
  entry ages out, a never-cached path can still show placeholder until a new decode
  succeeds.
- Re-enrichment is self-healing: a fact change makes the stamp mismatch, so the
  asset re-queues with no cancellation logic.
- Local disk grows as the library materializes until macOS evicts uploaded, idle
  files, and never below the free-space floor; this is an accepted, deliberate cost of
  complete coverage, not a leak.
- Background downloads start only while the machine has room for them (ADR 0057): under
  memory pressure, a serious thermal state or Low Power Mode, no new background download
  starts, and the waiting ones start in the step the room opens; how fast the downloads
  run follows the machine. No download is made for a digest alone (§12): a cloud-only
  file's digest waits until its bytes are local for another reason. Descriptions (ADR 0053)
  run while Otos is the active app and at memory-pressure warning (ADR 0057
  decision 8).
- A future metadata-driven feature (sort, filter, inspector) must use the scalar
  columns/detail JSON on demand or propose its own measured index/resident structure
  in a new spec; it cannot assume metadata is resident in the grid path.
- Thumbnail files are owned overlay: they are deleted when their row is purged by
  proven deletion or explicit library removal (ADR 0008 lifecycle).
- Orphan hidden staged thumbnail temp files are also deleted at app-owned
  thumbnail-store startup, limited to the Application Support thumbnail directory.
  Originals and user media folders are never touched by that cleanup.
- **A derived file lives exactly as long as a row names it.**
  - Every promotion into a final name happens inside the write transaction that names it. That includes a camera's provisional thumbnail, which a row takes only when it has none and never over one Otos rendered.
  - A name a write stops holding is counted out in that write, and its file is deleted once the write commits (`DerivedFolder.unname`). A purge does this for what the rows it removed named; a root whose path changed moves its files to the new names inside the write that renames its rows.
  - **Counters.** The folder's files and allocated bytes by kind are stored counters (`derived_folder`, v72), changed in the same transaction as the write that names or unnames a file. A launch logs them (`op=derived.folder phase=counted source=counters`) without listing the folder.
  - **A reconciliation runs only when a fact says leftovers can exist.** A file can outlive every row that named it only when a change to the folder did not finish: a write that rolled back after promoting, or a process that ended in the middle of a change. `DerivedFolder` counts changes in flight and keeps a marker file for the session (`DerivedFolder.open`); a quit removes it only when no change is in flight and none rolled back. A launch whose previous marker is still there, or whose counters are unknown, owes one reconciliation; every other launch lists nothing.
  - When owed, `CatalogStore.reconcileDerivedFilesIfOwed` runs once, as the last admitted background load, after the first grid. It reads the protected names in short keyed pages of rows: every name a row holds and every name a present row's identity derives, kept as 128-bit keys. Names are a hash of identity, so a row protects its own names even while its column is empty. It streams the folder's top level with `readdir` and `fstatat`, keeping only names and sizes. It deletes each page of unprotected files in a short write transaction that leaves out every name a write promoted since it began; a promotion notes its name in its own transaction, so no deleted file can have become named. The counters then take the census, and `op=derived.reconcile phase=finish` logs why it ran, what it removed and the counters' drift.
  - The same pass removes the retired JSONL diagnostics sink's files (ADR 0015).
  - Measurements: `docs/research/2026-11-16-derived-file-orphans.md`.
- Existing generated thumbnails from an older private format may be deleted
  manually during a development increment; the app does not carry a compatibility
  loader or migration path for generated thumbnail overlay.
- Stalled provider materialization requests are retried every second within the
  same timeout and attributed in diagnostics, but Otos still cannot guarantee a
  third-party provider will materialize a file before the timeout.

### Living Documentation Impact

- ADR 0008 — point 6 and the MECE cloud-materialization bullet amended
  to permit eager full-library materialization and reference this ADR.
- `CLAUDE.md` — the cloud-materialization baseline paragraph amended the same way.
- `docs/requirements.md` — add ENR-001…ENR-010 (Current); update APP-001, APP-006,
  APP-009, APP-010, and ARC-034.
- The enrichment implementation spec this ADR is the decision record for, the spec that
  changes the thumbnail private file format to JPEG and documents manual old-thumbnail
  deletion, and the spec that records the one-second provider re-request cadence and durable
  result attribution fields: all three were deleted with the specs folder, and their decisions
  live here and in requirements.
- `docs/index.md` — register this ADR.
- `docs/architecture.md` — add the enrichment data flow and the coordinator's role.
- ENRICHMENT-IMPLEMENTATION-PLAN.md — deleted (its decisions now live here and
  in requirements).

## Confirmation

- ENR-001 and ENR-011 (every item enriched, viewport first): `EnrichmentCoordinatorTests`,
  `CatalogStoreEnrichmentClaimTests`, `EnrichmentScheduleTests`.
- ENR-002 and ENR-010 (tile rendering, no media I/O on the MainActor):
  `MediaAssetTilePresentationTests`, `TileContentStoreTests`, `ImageMemoryTests`,
  `MediaGridPaintInvariantTests`.
- ENR-004 (thumbnails are app-owned files): `ThumbnailStoreTests`,
  `CatalogStoreThumbnailLifecycleTests`, `DerivedFileLifecycleTests`.
- ENR-005, ENR-006 and ENR-007 (cold metadata, disjoint columns, per-product staleness):
  `CatalogStoreEnrichmentTests`, `MetadataRefresherTests`, `MediaEnricherTests`.
- ENR-008, ENR-009 and ENR-014 (eager materialization, claiming, routing):
  `MaterializationCoordinatorTests`, `FreeSpaceLedgerTests`, `EnrichmentAdmissionPolicyTests`,
  `EnrichmentCoordinatorTests`.
- ENR-012 and ENR-003 (capture timestamps and their projections):
  `CatalogStoreSchemaMigrationTests`, `CaptureInstantTests`, `CaptureLocalTimeTests`.
- ENR-029 and ENR-031 (undecodable stills and videos): `DecodeVerdictTests`, `VideoFaceTests`.
- ENR-034 (a cloud-only original that owes only its digest): `DigestDownloadsTests`.
- ENR-027 and ENR-032 (walks read covering indexes): `CandidateWalkTests`,
  `CatalogStoreQueryPlanTests`.
- ARC-034 (the materialization gate before byte reads): `FileMaterializationTests`,
  `MediaEnricherTests`.

## Retirement proof

This ADR adds enrichment storage; it retires the placeholder-grid framing that the
grid shows no derived products. Updated, not deleted: requirements APP-001,
APP-006, APP-009, APP-010 (the grid now renders thumbnails and video badges),
and ARC-034's "bounded" materialization phrasing (eager full-library is now
permitted, owned here). ADR 0008 point 6 is amended to permit eager full-library
materialization and to point here for the enrichment specifics. No schema or type
was removed by ADR 0010's clean schema reset; there is no migration compatibility
path for pre-user enrichment schema changes.

Retiring this decision would need a measured case it cannot meet: a cross-asset metadata
feature whose queries the scalar columns and detail JSON cannot serve, a thumbnail format
shown correct for every input the JPEG path handles, or a trace showing derived work cannot
keep up without a maintained backlog, recorded in a superseding ADR.

## Reversal plan

If metadata must become resident (a cross-asset metadata feature ships), add a
resident sparse structure or additional SQL indexes in a new spec and keep the
detail JSON as long-tail preservation. If eager full-library
materialization proves unacceptable (disk pressure), narrow point 6 back to on-
demand-plus-viewport materialization — the coordinator's `eagerMode` latch is the
single switch that governs the background fill. If candidate queries are measured
too costly at scale, introduce a maintained partition behind the same Store query
boundary without changing the storage
model.
