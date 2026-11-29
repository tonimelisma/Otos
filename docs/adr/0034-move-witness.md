# 0034. A move outside Otos keeps its overlay when a byte-free witness proves it

- Status: accepted
- Date: 2026-10-25

## Context and problem

Asset identity is the filesystem path (ADR 0008). A file renamed or moved outside Otos
— in Finder, or on another device and synced down — showed up as one deletion plus one
addition, and the deletion purged everything Otos held for the file: its like or
dislike today, its edit recipe (ADR 0036). The per-file event path
made it worse: a renamed-away path is an `.upsert` event that finds nothing, so the old
row lingered as a stale duplicate until the next full scan purged it.

Checksum identity was rejected (`docs/research/2026-10-24-asset-identity-and-out-of-app-moves.md`):
hashing a moved file downloads it when it is cloud-only, other apps rewrite metadata
in place, and duplicates are ambiguous. The research also measured that a file's
identifier on its volume (its inode) survives a Finder rename or move, and experiment R2
(`2026-10-25-cloud-drives.md`) showed OneDrive applying remote renames and moves as in-place renames:
same inode, same size, same birth time, cloud-only or not, while the modification time
changed on one rename and one move.

## Decision drivers

- Asset identity stays the path (ADR 0008); a witness is a scan fact, never an identity.
- A move outside Otos keeps the user's like, dislike and edit recipe (ARC-033).
- No bytes are read and nothing is downloaded to recognize a move.
- An ambiguous match pairs nothing: a wrong pairing is worse than a lost overlay.

## Considered options

### A byte-free witness: file identifier, size and creation time on one volume (chosen)

- Good: survives Finder renames and moves and OneDrive's remote renames and moves as
  measured; reads only inode metadata.
- Bad: does not cover a move across volumes, a provider that deletes and recreates, an
  account re-link or reinstall, or a row that predates the column until its first scan.
- Failure modes: an uncovered move is the ordinary purge-and-add, and the overlay is lost.

### Checksum identity or relink by hash

- Good: matches content whatever the path.
- Bad: hashing a moved file downloads it when it is cloud-only, other apps rewrite metadata in
  place, and duplicates are ambiguous (Context and problem).
- Failure modes: a cloud-only library downloads on every move; a rewritten file loses its
  overlay anyway.

### Thumbnail matching

- Good: tolerant of metadata rewrites.
- Bad: needs a rendered thumbnail of the new file, which needs its bytes, and still cannot
  tell duplicates apart.
- Failure modes: a duplicate takes another photo's overlay.

### Provider item identifiers (`NSFileProviderManager.getIdentifierForUserVisibleFile`)

- Good: the provider's own identity for an item.
- Bad: documented for the provider's own use, failed for a third-party caller in
  `docs/research/2026-10-25-cloud-drives.md`, and unavailable outside a provider domain.
- Failure modes: no identifier at all for most roots.

## Decision

Every scan upsert records each file's identifier on its volume
(`URLResourceKey.fileIdentifierKey`, the inode) in `media_asset.file_identifier`, an
additive migration (`v2_media_asset_file_identifier`, ARC-043). It is a scan fact like
size and dates, never an identity.

When a scan or a file event upserts a path that has no row,
`CatalogStorePersistence.movedRowWitnessed` looks for the row it moved from. It pairs
only when all of the following hold:

- exactly one row anywhere in the catalog has the same identifier, size and creation
  time (whole seconds);
- that row's root is on the same volume (`st_dev`);
- that row's own path no longer exists on disk (`lstat` → `ENOENT`).

The row then takes the new root and path in the same write, children follow through
`ON UPDATE CASCADE`, and the upsert refreshes its filesystem facts. The pairing is
logged as `op=catalog.scan.reconcile phase=moveWitnessed`. Anything else pairs nothing
and stays the ordinary purge-and-add.

- **Modification time is not in the witness**, because OneDrive rewrites it on remote
  renames and moves. A pair whose modification time changed keeps its enrichment
  stamps, which then mismatch, so the file is enriched again; correctness over a saved
  download.
- **Reads no bytes and downloads nothing.** `lstat` and the resource values are inode
  metadata.

## Consequences

- Finder renames and moves keep their overlay, within a root or across roots on one
  volume, and so do OneDrive's remote renames and moves as measured. The per-file event
  path moves the row at once instead of leaving a stale duplicate.
- Not covered:
  - a move across volumes, which is a copy and a delete with a new identifier;
  - a provider that applies a remote change as delete-and-recreate;
  - an account re-link or reinstall that recreates every file;
  - a file whose old row predates the column, until its first scan records the
    identifier.
- A copy has a new identifier and a hard link keeps its old path, so neither is mistaken
  for a move.
- The first scan after the migration writes the identifier into every row it observes.

## Confirmation

ARC-033's move-witness clause is validated by `OtosTests/CatalogStoreTests.swift` and
`OtosTests/CatalogStoreFilesystemEventTests.swift`; the additive `file_identifier`
migration (ARC-043) by `OtosTests/CatalogStoreSchemaMigrationTests.swift`. Review rule: a
witness that reads bytes, or uses the identifier as identity, contradicts this ADR.

## Retirement proof

Retired only if Otos adopts a durable identity that survives moves without reading bytes (a
superseding ADR to ADR 0008), or if measurement shows the witness pairing files that did not
move.

## Reversal plan

Remove `CatalogStorePersistence.movedRowWitnessed` and its call in the upsert path; a move
outside Otos is then a purge-and-add again and loses its overlay. The `file_identifier` column
can stay (additive) or go in a later migration; ARC-033's move clause is retired with it.
