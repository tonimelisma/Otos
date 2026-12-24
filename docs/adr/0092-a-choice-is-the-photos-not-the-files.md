# 0092. A choice is the photo's, not the file's

- Status: accepted
- Date: 2026-12-23

## Context and problem

A photo can be several files: a RAW, the camera's still, the still Otos converted, an iPhone's
original and the copies Photos rendered (ADR 0052, ADR 0089). Like, Dislike and Not Rated were
written on the file shown. A photo Liked on its HEIF and later marked Not Rated on its conversion
held both: a Liked filter hid the other files and brought the HEIF forward alone, as a photo with
no RAW. A file converted or found later knew nothing of a Like said since. Serves ARC-074,
APP-075, APP-086.

## Decision drivers

- What the user says of a photo is said once, whichever file the window shows.
- What makes files one photo is derived, never stored (ADR 0052), and depends on a setting
  (APP-094) that the catalog does not hold.
- Every read that tests a choice — orders, counts, filters, On This Day, search — reads one
  indexed column, and stays as it is.
- Photos rated file by file before are brought in line, without losing a Like or a Dislike.

## Considered options

### Write the choice on every file of the photo (chosen)

- Good: every reader is unchanged and agrees, as with identical copies (ADR 0054); a proven
  deletion of one file leaves the choice on the others.
- Bad: the files must be brought in line again when what makes them one photo changes.
- Failure modes: a file that joined a moment ago shows its own choice until the background pass
  that its change asked for has run.

### Resolve the photo's choice in each read

- Good: a choice is written once.
- Bad: every filter, count and order would need the stacks before it could test a row, which no
  index can answer.
- Failure modes: a read that forgets the rule shows another answer than its neighbour.

### SQLite triggers, as for identical copies

- Good: no write can miss it.
- Bad: the pairing rule is Swift's and depends on a preference; a second copy of it in SQL would
  come to disagree with the first.
- Failure modes: a photo shown separately shares a choice, or one shown as one does not.

### A schema migration for the photos already rated

- Good: runs once, before the first read.
- Bad: a migration knows neither the user's pairing nor the rule, and a later change of the
  setting needs the same pass again.
- Failure modes: it joins the choices of a RAW and a JPEG the user keeps apart, which cannot be
  undone.

## Decision

Every file of a photo holds the photo's choice, written by the Store through one owner,
`PhotoChoiceSQL`, whose only rule of what is one photo is `PhotoStackRule`'s.

- **An act** is written on every file of its photo in its own transaction, under one act number,
  with every identical copy of those files and the files of the copies' own photos: the set is
  closed over both relations.
- **The latest Like or Dislike wins** wherever files of one photo disagree; `media_choice_sequence`
  says which it is. Not Rated never wins over either. An act writes the whole photo, so files
  disagree only when they were rated apart, and Not Rated said of one of them then, as when
  clearing the Like of a duplicate, was not said of the photo. The two mistakes also differ: a
  Like that comes back is seen and cleared with one key, one that is gone is not noticed.
- **Joining.** A change of which files there are, or of what makes them one photo, asks one
  coalesced task to settle the photos of the rows it names. It finds disagreements in a background
  read and takes the writer only for those.
- **An import** settles its copy in the landing's transaction: the choice the copy carries is its
  source's, so it decides only for a photo nobody rated.
- **Existing photos** are settled by the same task over every Liked or Disliked row, once the
  Store has been told how the user pairs files at launch, and again whenever that setting changes.
  This is the migration; it is a pass rather than a schema step because the setting is not in the
  catalog. On a catalog already in line it only reads.
- **A burst's frames are photos of their own** and are chosen apart.
- **The window** holds a choice on every file of the photo in the step that applies the act, so a
  filter lets the whole photo go at once.

## Consequences

The filter, counts and stacks can never show half a photo's choice for longer than one background
pass. Showing RAW and JPEG separately keeps what each file holds, and showing them as one again
takes the latest Like or Dislike. A choice made on one file while they were separate is then the
photo's.

## Confirmation

ARC-074 by `OtosTests/PhotoStackStoreTests.swift`; the window's half (APP-086) by
`OtosTests/CatalogWindowViewModelChoiceShownFirstTests.swift`. `op=photo.settle` logs each
launch pass and each pass that changed a file, with what it read, changed and cost, and
`op=photoChoice.settle phase=overruled` names each file whose Like or Dislike it replaced.

## Retirement proof

A catalog that stores which files are one photo, kept true by every write, with the readers
measured against today's.

## Reversal plan

Delete `PhotoChoiceSQL`, write acts on the named rows again and drop the pass. Each file keeps the
choice it last took; which files were rated apart before is not kept.
