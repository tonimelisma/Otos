# 0091. RAW versions as wishes the files are reconciled with

- Status: accepted; a full disk, and what becomes of a RAW downloaded to be converted, by
  [0095](0095-a-raw-downloaded-to-convert-leaves-again.md)
- Date: 2026-12-22

## Context and problem

ADR 0089 turned each choice about a RAW's versions into a request that the queue drained and
dropped. Three things followed, all seen importing a 30 GB card with 280 RAWs. The card waited
in the Mac until every conversion had ended, five to eight hours, though every file was already
copied and checked. Each conversion started minutes after its RAW was copied, so the RAW was by
then a cloud placeholder and had to be downloaded again: 24 s of a 58 s conversion. And Cancel
dropped the requests, leaving 278 photos half done with nothing to say so or finish them. Serves
MED-007, MED-008, MED-009, APP-119 and APP-120.

## Decision drivers

- The files are the truth: doing a photo's work again finds it done and does nothing.
- Copying a card and converting its RAWs are separate jobs: neither waits for the other.
- No choice ever leaves a photo without a file, whatever fails and whenever it stops.
- Stopping work never forgets what the person asked for.

## Considered options

### A wish per RAW, reconciled with the files (chosen)

- Good: a wish says what the files should be, not a step to take, so a crash, a pause or a second
  pass needs no bookkeeping: the reconciler reads the shot and does only what is missing.
- Good: an import's only job is copying, so the card goes as soon as its copies are proven.
- Bad: a pause keeps rows the person may never resume; they show as waiting until they do.
- Failure modes: a wish whose conversion fails ends, and the photo keeps every file, as before.

### Keep requests, and erase the card after the copies

- Good: the smallest change.
- Bad: Cancel still forgets, and conversions still start after the whole import, from bytes that
  may have left the Mac.

### Convert from the card

- Good: the bytes are local by construction.
- Bad: the card must stay until every conversion ends, which is what this decision removes.

## Decision

- **A wish per RAW** (`raw_version_wish`): the two choices of ADR 0089, the Move to Trash command
  everything it lets go belongs to, the import that wished it, and whether it is paused. It is
  kept until the RAW's files match it. An import writes a RAW's wish in the transaction that
  settles its copy; Manage RAW Versions… writes the wishes of the photos it is given, in place of
  any they had, so a choice that changes nothing ends a wish and keeps the photo as it is.
- **The reconciler** (`RawVersionCoordinator`) reads each wish's shot as the catalog holds it, makes
  the conversion when one is due, then lets go of what is not kept and ends the wish in one
  transaction, as ADR 0089 ordered it. A photo whose files already match is decided with nothing
  to do. Up to three photos are worked on at once: the render lane develops one RAW at a time, and
  the others bring their bytes and read their Auto meanwhile.
- **Imports copy; the reconciler converts.** While an import copies (`raw_version_import` stands),
  its RAWs are converted as their copies land, but nothing of their shots is let go: the camera's
  file may still be coming. The import ends its row when it stops copying, finished, stopped or
  cancelled; recovery ends what an earlier run left. Cancelling an import keeps the wishes of what
  it copied.
- **The card never waits for conversions.** Each source file is erased once its copy is proven, as
  any import's are (ADR 0027). A photo whose conversion then fails keeps every file in the library.
- **Pause, not Cancel.** The converting bar's Pause keeps every wish and works on none until Resume,
  through a quit; a photo being developed finds its wish paused before it is published.

## Consequences

- An import's batch count leaves out conversions, which take their RAW's batch while it copies.
- The card holds no copy of a RAW once it is erased; until the person empties the Trash, a RAW that
  was let go is in the Trash alone, as it was after ADR 0089's wait.
- A paused wish keeps its photos marked as waiting (APP-119) until resumed or replaced.

## Confirmation

- `RawVersionCoordinatorTests` (MED-007, MED-008, MED-009): a RAW converted while its import copies
  and let go once the copies are done, an import a crash ended, Pause through a relaunch and Resume,
  a wish replaced by one that changes nothing, a card erased while its RAWs convert, and a cancelled
  import whose copies keep their wishes.
- `CatalogWindowViewModelRawVersionsTests` (APP-118, APP-120): Keep As Is, and the bar's Pause and
  Resume.

## Retirement proof

A conversion as cheap as a copy, done inside the copy itself, which would leave nothing to wish.

## Reversal plan

Drop `paused`, write requests at the end of an import again, and have an erasing import wait for
them. The wish rows migrate as requests.
