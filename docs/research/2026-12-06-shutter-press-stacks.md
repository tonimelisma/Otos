# The files of one iPhone shutter press (macOS 27, 2026-12-06)

## Question

An iPhone Portrait photo synced from an Immich account shows twice in the grid. The two
copies are `<name>.heic` and `<name> 1.heic`, each in its own asset folder, one with the
depth effect rendered. What says that two files are one shot, and how many files does a
reference library hold that this would stack?

## The fact: Apple's capture request identifier

Apple's MakerNote has an ASCII tag `0x0020`, a UUID that ExifTool names
`ImageCaptureRequestID`. Every file one shutter press makes carries it: the original and
the copies Photos renders from it (an edit, a Portrait's depth effect). The only staged
HEIC from the reference account was read with the parser's own tag walk. It carries
`0x0011` (content identifier), `0x0020` (an ASCII string of 37 bytes, a UUID and its
terminator) and `0x002B`.

The other identifiers in the MakerNote do not fit:
- The content identifier (`0x0011`) pairs a Live Photo's still with its movie.
- The burst identifier (`0x000B`) is shared by every frame of a burst.
- Neither names one press.

File names (` 1`, `(1)`, `_edited`) are how one server stages copies. They are not a fact
about the files.

## Shape of the reference library (read-only)

These are counts read from the reference catalog (171,421 items). Its metadata records
predate the identifier, so no record holds it yet.

| | Count |
| --- | --- |
| Apple HEIF and JPEG stills, by root | 10 (camera), 1,226 (library), 827 (camera), 30,518 (account) |
| Account stills sharing a name but for a copy's ` 1` and a capture time | 577 pairs |
| Account Apple stills whose capture second another Apple HEIF/JPEG still shares | 5,781 |
| Stored HEIF records by revision | 25 none, 337 r1, 85 r2, 1,965 r3, 22,024 r4 |
| Stored JPEG records by revision | 1 none, 1 r0, 11 r1, 20 r2, 8,112 r3 |

`best_capture_local` on the account holds whole seconds, so stills taken in the same second
share it too. The 577 name pairs are the best estimate of shutter presses until the
identifiers are read. `ReferenceShapedCatalog` generates that shape: a request on every
Apple still of each root, and 577 pairs sharing one on the account.

## Reading the identifier for cloud-only files

MediaMetadata's HEIF revision rises to 5 and JPEG's to 4 with the identifier, so
`MetadataRefresher` re-reads every such record whose bytes are local. An account's
originals are mostly not local: re-reading means downloading. Three options:

- **Download every stale Apple still: 30,518 files on the account.** All of them, for the
  few thousand that can be in a press.
- **Download none: the account's presses never stack.** But the account is where they
  were found.
- **Download an Apple HEIF or JPEG still whose capture time another such still of its root
  shares (chosen): 5,781 files, a fifth.** Every file of one press carries the press's
  capture time, so a press's files are all among them. The capture time only narrows
  which bytes are worth fetching. The identifier alone decides which files are one
  photo. This is the Live Photo precedent (ADR 0041), whose candidates are narrowed by
  maker and record age.

The probe for a shared capture time seeks `idx_media_asset_best_capture_root_desc` (root,
capture time). On the reference catalog, the count above took 0.7 s for every Apple still
of every root.

## Conclusions

- A third kind of stack, `capture`: two or more stills of one root, in any folders,
  carrying one capture request identifier and in no RAW+JPEG pair. It is one photo, like a
  pair: unbadged, its files switched in Info and the edit panel (`HEIC 1`, `HEIC 2` where
  their types are alike), and one frame of a burst.
- Stored as `media_asset.capture_request_identifier` (schema v91), read through
  `idx_media_asset_capture_request`: root and identifier, over the rows carrying one, the
  shape of `idx_media_asset_burst`. The read groups the identifiers two present stills
  share in the index's order, with no sort. SQLite 3.54 never plans an index as covering
  for a query that reads a generated column such as `best_kind`: with kind and presence
  as key columns as well, the plan was still `USING INDEX`, reading each carrier's row.
  So they are left out.
- Cloud-only stills are fetched only as the table's third option says.
