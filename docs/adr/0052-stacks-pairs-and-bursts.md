# 0052. A RAW+JPEG pair and a burst are stacks, one photo until expanded

- Status: accepted
- Date: 2026-11-13

## Context and problem

A camera set to RAW+JPEG writes each shot twice: `DSC01234.ARW` and `DSC01234.JPG` side by
side. Otos catalogs every image as its own row, so the grid, On This Day, People, Places and
search show each such shot twice; the reference library holds 5 338 such pairs. An iPhone burst
writes one file per frame, all carrying Apple's burst identifier; a burst shows as a run of
near-identical tiles. The survey `docs/research/2026-11-13-stacks-pairs-and-bursts.md`
compares Apple Photos, Lightroom Classic and desktop, Google Photos, Immich, digiKam and
Capture One.

Decided on 2026-11-13:

- RAW+JPEG pairs and bursts are each one photo everywhere, not only in On This Day;
- the shown file of a pair is the camera JPEG by default, as in Apple Photos, and switching to
  the RAW is prominent, not a menu item alone: in the edit panel and the loupe, and from the
  grid;
- a pair expands like a burst when its badge is clicked;
- a burst expands in place in the grid, as in Lightroom Classic, not in a separate view;
- Move to Trash on a collapsed burst trashes every frame, as Apple Photos does;
- Move to Trash on one file of an expanded pair trashes only that file;
- switching an edited pair's shown file keeps each file's own edit;
- iPhone bursts stack by their identifier; camera bursts were to stack by the drive mode the
  camera records in each frame, never by timing (2026-11-13, after
  `docs/research/2026-11-13-camera-burst-detection.md` found no timing threshold in the reference
  library). The frame number alone cannot bound one burst (below), so camera bursts do not
  stack until a fact that does is read.

ADR 0041 already makes a Live Photo one item: the motion movie is hidden by an SQL rule
evaluated where it is used, and Move to Trash takes both files.

### MECE Decision Scope

This ADR owns: what makes a stack; the key member and the stored choice of it; collapsing and
expanding; which member each action uses; how a stack counts; and the stem key.

It references but does not own: Live Photos (ADR 0041), which stay one item that never
expands, because the movie is not a photo to choose; duplicates (ADR 0042), which group copies
and never stacks; the overlay lifecycle (ADR 0008); the tile and loupe surfaces
(`docs/design/design-system.md`).

## Decision drivers

- A stack is derived from facts, never authored: no second source of truth that drifts
  from the files (ADR 0008).
- One path per action: expanding in place, never a second browser.
- A wrong stack hides photos, so a stack forms only from a fact that names it.
- Expanding never re-queries and never clears the selection.
- One owner of the stem key, following the volume's case and normalization (ARC-056).

## Considered options

How stacks are formed and hidden:

### Derive stacks in Swift from read candidates, collapse them in projection (chosen)

- Good: nothing about a stack is stored; expanding re-collapses the order already read, so
  it never re-queries and never clears the selection; the rule applies the volume's own stem
  equality.
- Bad: every count reads stacks, so a consumer that counts asset IDs directly changes to
  count stack keys; the Store reads every candidate still with the order.
- Failure modes: stacking every import batch costs hundreds of milliseconds a pass, so only
  the batches the window shows are counted.

### Hide members in the scope SQL, as Live Photos are

- Good: counts would be right for free.
- Bad: expanding would need a new query and a scope change.
- Failure modes: expanding clears the selection.

### Store stacks as rows

- Good: a stack read once, not derived on each read.
- Bad: a stack is a fact of file names and capture metadata; storing it would make a second
  source of truth.
- Failure modes: stored stacks drift from the files.

### Evaluate the pair rule in SQL, as `LivePhotoSQL` is

- Good: the pairs decided where they are read.
- Bad: SQLite's `lower()` folds ASCII only, so SQL could not apply the volume's own stem
  equality; the rule runs in Swift over candidates SQL reads, cutting each candidate's
  stored name key (ARC-056).
- Failure modes: names that differ only beyond ASCII case would not pair.

Which file of a pair is shown, and what the choice is called:

### The camera JPEG by default, with Make Key Photo (chosen)

- Good: Otos shows the camera JPEG, as Apple Photos does, and switching to the RAW is
  prominent.
- Bad: a Lightroom Classic user sees the JPEG first.
- Failure modes: when the chosen member is gone, the default applies again.

### Show the RAW by default, as Lightroom Classic does

- Good: familiar from Lightroom Classic.
- Bad: Otos shows the camera JPEG, as Apple Photos does.
- Failure modes: none recorded.

### Apple's "Use RAW as Original"

- Good: Apple Photos' own name for the choice.
- Bad: "Original" already names a photo without its edit in Otos.
- Failure modes: one word for two things.

Where a burst expands:

### In place in the grid, as in Lightroom Classic (chosen)

- Good: expanding in place keeps one path per action.
- Bad: an expanded burst's frames take a band of the grid.
- Failure modes: none recorded.

### A separate burst view (Apple, Google)

- Good: familiar from Apple Photos and Google Photos.
- Bad: a second browser duplicates every action.
- Failure modes: two paths per action that disagree.

How camera bursts stack:

### Camera frames do not stack until a fact names the sequence (chosen)

- Good: no stack hides a photo it should not.
- Bad: a camera's burst shows frame by frame.
- Failure modes: none beyond the missing stack.

### Group camera bursts by time

- Good: works for any camera.
- Bad: the reference library shows no gap that separates burst frames from quick single
  shots: stacking at 0.15 s joins 0.8 % of shots, at 0.5 s 29.4 %. The camera already
  records what it did.
- Failure modes: a wrong stack hides photos.

### Bound a camera burst by its file numbers

- Good: no metadata to read.
- Bad: Otos's import naming removes the camera's counter, and the a6700 records no serial
  Otos reads (`docs/research/2026-11-13-camera-burst-detection.md`).
- Failure modes: its `_NNN` suffix or a counter reset makes frames of two bursts satisfy the
  rule.

## Decision

**What makes a stack.** A stack is derived from facts, never authored:

- **A pair:** in one root and one folder, one file of kind RAW and one processed still whose
  stem keys match, and no third still with that stem key. Any other count pairs nothing, but for
  a shot that holds a still Otos converted from its RAW, which holds every still of its stem and
  shows the conversion first ([ADR 0089](0089-raw-versions-converted-and-kept-as-chosen.md)).
- **Pairs are the user's choice.** Settings ▸ General ▸ "Show a RAW photo and its JPEG or
  HEIF as one photo" is on by default. Off, the rule makes no pair (`RawPairing.separate`) and
  every file is its own photo, everywhere the stacks are read; bursts still stack. The choice
  is a view preference (`@AppStorage` key `stacks.rawPairsAsOne`), handed to the Store as a
  mutation at launch and on each change; the Store reads it with every read it starts and
  notifies `.stacks` when it changes, so each scope re-reads under the new rule. Nothing is
  stored about a pair either way, so turning it off and on loses no key choice.
- **A shutter press** (amended 2026-12-06, below): in one root, in any folders, two or more
  stills carrying one capture request identifier and in no pair. One photo, like a pair.
- **A burst:** in one root, two or more frames whose stills carry the same burst identifier
  (an iPhone's). A pair or a shutter press is one frame of the burst; its files expand as one
  photo's inside the expanded burst.
- **Not a burst: a camera's continuous frames.** MediaMetadata reports the number a Sony body
  records for each frame of a continuous sequence (`continuousShootingFrame`), and the stored
  metadata record keeps it. It says where a frame stands in its sequence, not which sequence:
  once the user deletes a burst's leading frames, its frame 3 after the previous burst's frame
  2 rises like the next frame of that burst, whatever day or folder it is in, and a collapsed
  stack would hide it and Move to Trash would take it. Nothing else the a6700 records bounds a
  sequence: its `ShutterCount` counts the mechanical shutter only and stands still under the
  electronic shutter, and ExifTool documents no shot counter for it
  (`docs/research/2026-11-13-camera-burst-detection.md`). A wrong stack hides photos, so camera
  frames do not stack; a fact that names the sequence, read by the library, would let them.

The identity of a stack is the derived key (`PhotoStackID`: kind, root, stem key or burst
identifier). The Store
reads every candidate still — each present RAW and processed image in a folder that holds a
present RAW and another present still, and every present still carrying a burst identifier —
whatever the scope or filter, so a filter that hides one file never unpairs the
other — in the transaction that reads the order. A folder with one still can hold no pair: an
Immich account stages each asset in its own folder, and its lone RAWs were 10,906 of the
reference library's 25,944 candidates (`docs/research/2026-11-16-window-reads-reference-catalog.md`). From the candidates
the pure `PhotoStackRule` decides the stacks in Swift, through the same stem key companions use. Nothing about the stack is stored. `media_asset.burst_identifier` becomes a column, written with every metadata record
like `content_identifier` and backfilled from the stored metadata JSON.

**The stem key has one owner.** Companion pairing, import naming bundles and stacks compare
stems through one key that follows the volume's case and normalization (ARC-056's
`FilesystemNameKey` semantics), replacing the unconditional `lowercased()` the first two used.

**The key member.** A collapsed stack shows its key member:

- a pair's default key is the processed file (the camera JPEG);
- a burst's default key is its first Liked frame, else its first frame in capture order;
- the user's choice, Make Key Photo, outranks the default.

The choice is overlay on the member it names: `media_asset.stack_key_chosen_at_unix_ms`, so a
move carries it and a deletion purges it with its row (ADR 0008), with no stack table that
could outlive its files. The latest stamp among a stack's members wins; Make Key Photo stamps
the chosen member and clears the others, and undo writes the previous stamps back. When the
chosen member is gone, the default applies again. A burst's choice is its own column,
`media_asset.burst_key_chosen_at_unix_ms`: a frame can be a pair, and one stamp for both would
make switching a frame's `JPG`/`RAW` choose the burst's key, and choosing a key frame clear the
other frames' pair choices.

**Two levels.** A pair is one frame of a burst, so the projection collapses pairs first and then
bursts over what remains, and each tile carries its pair and its burst with whether each is
expanded. A stack is collapsed only while two of its units are present in the scope: a pair's
files, a burst's frames, an expanded pair's two files counting as one frame. A collapsed burst's tile stands for the burst; on an expanded burst's band a pair frame
is still a collapsed pair with its own badge.

**Collapsing and expanding.** The Store reads the full order with each row's stack key. A pure
projection pass after search collapses each stack to its key member, keeping the full order
for reuse, so the grid, day sections and their counts, On This Day, the map and the empty
state all see the collapsed list. Expanding is a window intent that names stack keys,
held outside the query descriptor, so it never re-queries and never clears the selection: the
projection re-collapses the order it last read, with its day buckets and map coordinates,
which it keeps while no fact the order depends on changes (ADR 0005); and a pass whose
order, stacks and expansions are those of the last collapse reuses that collapse. An
expanded stack's members are ordinary tiles, in capture order, on one band.

**Actions.** Anything that uses the picture uses the key member: view, compare, story, edit,
crop and rotation, curation, copy, share, open with, drag, export, Info's picture facts.
A choice made on it is every file of its photo's (ADR 0092). Curation being the key's, a collapsed stack is Liked or Disliked as its key is
(`PhotoStack.keyChoice`): a surface that judges photos by their choice judges a stack by its
key, so On This Day, which leaves Disliked photos out, leaves out every file of a stack whose
key is Disliked, and a Disliked RAW behind a JPEG key leaves the JPEG. That is one answer
(`OnThisDayPicks.shows`), asked by the cards and by the years-or-months match alike, so a year
whose only photos are such a stack is not offered (ADR 0049).
Anything that changes files acts on every member of a collapsed stack: Move to Trash, Reveal in
Finder, import and reorganization. A member of an expanded stack is an ordinary photo for every
action, Move to Trash included: it trashes that one file. Each member keeps its own overlay but for the choice, which is the photo's (ADR 0092);
nothing is moved between members when the key changes.

**Counting.** A stack counts once: day counts, On This Day's item counts, a person's photo
count, a map stack's count, an import batch's count in the sidebar and All Imports (the
stacks that hold its rows, collapsed over its rows alone, so a pair split across two
batches is a file in each, as each batch's grid shows it; counted only for the batches the
window shows, since stacking every batch costs hundreds of milliseconds a pass) and search results. A filter or search narrows a stack's members
first: a stack collapses only when two or more of its units match, and its tile is the key
member when that matches, else its first matching member; a single matching member shows as
an ordinary photo. The duplicates scope never collapses.

## Consequences

- The grid shows 5 338 fewer tiles on the reference library, and On This Day stops doubling.
- Every count reads stacks, so a consumer that counts asset IDs directly (People's photo count)
  changes to count stack keys.
- Migration v32 adds the key-choice stamp; v37 adds `burst_identifier`, filled from the
  stored metadata, and the burst's key-choice stamp; v42 added `continuous_shooting_frame`,
  which v46 drops with its index, restoring `idx_media_asset_burst`.
- A camera's burst shows frame by frame, as before it was read.
- The stem key change can pair a companion or naming bundle that differs only in Unicode
  normalization on a case-insensitive volume, where Finder already treats the names as equal.

## Amendment 2026-12-06: the files of one shutter press

An iPhone Portrait photo synced from an Immich account showed twice: the original and the copy
Photos rendered with the depth effect, each in its own asset folder (`<name>.heic` and
`<name> 1.heic`). Every file one press makes carries Apple's capture request identifier
(MakerNote `0x0020`, MM-056); on the reference library 577 pairs of the account's stills match
by name and capture time (`docs/research/2026-12-06-shutter-press-stacks.md`).

Options for what says two files are one shot:

- **The capture request identifier (chosen).** A fact the camera writes into every file of
  the press. Bad: only a read of the bytes gives it, so a cloud-only file is fetched once.
  Failure mode: a file whose writer drops the MakerNote stands alone, as it does today.
- **The names a server gives copies (` 1`, `(1)`, `_edited`).** One server's convention, not
  a fact about the files. Bad: Otos is for every library. Failure mode: two unrelated
  photos with one name and a suffix stack.
- **One capture time.** Two shots in one second share it, and the reference account stores
  whole seconds. Failure mode: a wrong stack hides a photo.

Decided:
- A third kind, `capture`, decided after pairs and before bursts: a file is in one photo, and
  a pair's files keep their pair. Like a pair, a press is one frame of a burst; its key is the
  member the user chose most recently (`stack_key_chosen_at_unix_ms`), else the first in name
  order, which on a server's staging is the original before its ` 1` copy.
- Collapsed, it is unbadged as a pair is; Info's and the edit panel's switch name its files
  by type, numbered where alike (DES-116, DES-117).
- It forms whatever the RAW pairing setting says: that setting is about RAW files.
- Stored as `media_asset.capture_request_identifier` (v91) and read through
  `idx_media_asset_capture_request`; `person_photo` carries it as it does the burst.
- A cloud-only Apple still whose record predates the identifier is fetched once (ENR-020)
  only when another Apple still of its root shares its capture time, about a fifth of an
  account's iPhone stills. The time narrows what is fetched; it never decides a stack.

## Confirmation

- APP-094 (stacks) is validated by `OtosTests/PhotoStackTests.swift` and
  `OtosTests/PhotoStackStoreTests.swift`.
- ARC-062 (the candidate read and its plans) by `OtosTests/PhotoStackCandidateTests.swift`,
  `OtosTests/CatalogStoreQueryPlanTests.swift` and
  `OtosTests/CatalogStoreSchemaMigrationTests.swift`, with the stack suites.
- ARC-056 (the one stem key) by `OtosTests/CatalogStoreTests.swift`,
  `OtosTests/ReorganizationPlannerTests.swift`, `OtosTests/MediaTransferPlannerTests.swift`,
  `OtosTests/LibraryReorganizationRunnerTests.swift` and the migration suite; ARC-045
  (companions) by `OtosTests/MediaCompanionInventoryTests.swift` and
  `OtosTests/MediaEligibilityTests.swift`.
- Review rule: no stack table and no stack stored as rows; camera frames do not stack by
  time or file number.

## Retirement proof

Retired only by a superseding ADR that shows stacks cannot stay derived (for example a
measurement where reading every candidate with the order breaks the window's read budget on
the reference library), or a product change that drops one photo per pair or burst. Camera
bursts stacking needs a fact the library reads that names a sequence, not a retirement.

## Reversal plan

Turning pairs off is already a setting (`RawPairing.separate`). To remove stacks: drop
`PhotoStackRule`, the projection's collapse pass and the expand intent, and count asset IDs
again; drop `stack_key_chosen_at_unix_ms`, `burst_key_chosen_at_unix_ms` and
`burst_identifier` in a schema migration (the key choices are lost); retire APP-094 and
ARC-062. The one stem key (ARC-056) stays, since companions and naming bundles use it.
