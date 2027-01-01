# 0089. RAW versions: converted and kept as the person chooses

- Status: accepted; where the choices are and how they are worded, by
  [0090](0090-raw-settings-in-one-tab.md); requests, the order, imports and cancelling superseded by
  [0091](0091-raw-versions-as-wishes-reconciled-with-the-files.md)
- Date: 2026-12-17

## Context and problem

A RAW weighs several times its picture, and few apps show it. A person may want each RAW developed
into a HEIF or JPEG, on import or for photos already in a library, and may not want to keep the RAW,
or the JPEG the camera wrote beside it. Until now the only files Otos wrote into a library were
copies from a card (ADR 0008), and a RAW's rendering left Otos only as a hand-off or an export
(ADR 0037, ADR 0038). Serves MED-007, MED-008, MED-009, ARC-073, APP-117, APP-118 and MM-057.

## Decision drivers

- Nothing on disk changes by default.
- No choice ever leaves a photo without a file, whatever fails and whenever it stops.
- What the person chose is undoable, and said before it is done.
- The files are the truth: a rebuilt catalog knows a conversion for what it is, with no sidecar.
- Converting and letting go are separate wishes; one never turns the other on.

## Considered options

### What to keep as a priority, apart from whether to convert (chosen)

- Good: six combinations, all meaningful, from two controls; a RAW that is the only version is
  never the one let go.
- Bad: keeping the camera's file and the conversion without the RAW cannot be chosen.
- Failure modes: a photo that cannot be converted keeps every file, and the person is told.

### Switches: convert, delete RAWs, delete the camera's files

- Good: each names one act.
- Bad: two of the eight combinations delete the only file of a photo, so the switches would have to
  disable each other.

### Lossy DNG, as Lightroom offers

- Good: still a RAW.
- Bad: no platform encoder, and other apps show it no better than the RAW.

### Conversions in Application Support, as previews are

- Good: the library does not change.
- Bad: takes the photo hostage: letting the RAW go would leave the picture only inside Otos.

### Known by name, by a sidecar or by the catalog alone

- Bad: a name is not proof, Otos writes no sidecar (ADR 0008), and a catalog fact is lost when the
  catalog is rebuilt. The mark is in the file: TIFF Software `Otos RAW Conversion`.

## Decision

- **Two choices** (`RawVersionChoice`), the same in Settings ▸ RAW Photos, for every
  import, and in Photo ▸ Manage RAW Versions…, for photos in a library: whether RAWs are converted,
  and to HEIF or JPEG; and which versions a photo with more than one keeps: all, the RAW without the
  camera's files, or a JPEG or HEIF only. Off and all by default. `RawVersionPolicy` alone turns
  them into files.
- **A conversion** is the RAW's full-size rendering with its edit, or with Auto where Settings
  applies it, written as a hand-off is, in HDR (ADR 0087), beside the RAW as `<stem> (Otos).heic`,
  never over another file. It has the RAW's metadata, dates, likes, people and places. A photo whose
  conversion shows its current edit is not converted again.
- **One photo** (extends ADR 0052): the RAW, the camera's files and the conversion. It shows the
  file made key, else the conversion, else the camera's, else the RAW, and the RAW while its edit is
  newer than the conversion. It stays one photo once the RAW is gone. Renaming and Reorganize keep
  the files together and keep ` (Otos)`.
- **Never a duplicate** (extends ADR 0042): Duplicates does not pair a conversion with the other
  files of its shot, which the person chose to keep; a copy of it elsewhere still pairs.
- **The order**, per photo (`RawVersionCoordinator`): develop into a scratch folder; under the
  library's namespace lease publish the file, read it back and catalog it; then, in one
  transaction, hide what is not kept behind a Move to Trash (ADR 0022) and end the request. A
  request is a row, so quitting or a crash resumes it. One undo brings back everything one import
  or command moved.
- **Its turn**: a conversion is a command the person gave, so its develop goes on the background
  lane ahead of every render enrichment queued there, behind only the one running. The lane
  stays one RAW at a time: a second RAW develop beside enrichment's would double the memory a
  develop holds, under the pressure an import's enrichment already makes. Run behind an import's
  enrichment in arrival order, the first conversions of a 280-RAW import waited 51–74 s for
  their turn against 6–25 s of develop.
- **Its thumbnail**: the conversion is the file its photo shows from the moment it lands, so it
  lands with a copy of the thumbnail the photo has, the RAW's or else the camera's file's, as an
  imported copy takes its source's (ADR 0009). It is unstamped, so the conversion's own rendering
  stays owed and replaces it. Landed without one, each photo of a 36-RAW import turned gray as it
  was converted. Rejected: drawing one from the new file before it lands, which decodes a
  full-size still to show the picture the photo already has.
- **Imports** decide only about files they brought. Copies are finished first. A run that deletes
  from its card waits, and a photo that could not be converted, or was not reached, keeps its files
  on the card too. What was let go is remembered with its card path, size and date, and is not
  imported again while the version kept is in the library; an explicit erase may delete it from the
  card under the same condition.
- **Settings reach a card already attached**, but for the two choices its own bar offers.

## Consequences

- Otos now writes files into a library on the person's request: CLAUDE.md's list says so.
- Letting a RAW go lets its edit go with it, though the conversion shows it. The sheet says so when
  no conversion does.
- A conversion is an ordinary photo: editing it edits a picture already developed.
- Undo leaves the conversion where it is.

## Confirmation

- `RawVersionPolicyTests` (MED-007): every combination, for every kind of shot.
- `RawVersionCoordinatorTests` (MED-007, MED-008, MED-009): a failed conversion, a taken name, a
  cancel while developing, an interrupted import, and a card that keeps what was not converted.
- `PhotoStackTests`, `PhotoStackStoreTests` (ARC-073); `RawConversionTests` (MM-057).
- `CatalogWindowViewModelRawVersionsTests`, `ImportBarPresentationTests` (APP-117, APP-118).

## Retirement proof

A platform RAW format as small as a HEIF that other apps show, which would leave nothing to convert.

## Reversal plan

Remove the settings, the command and the queue. Conversions stay ordinary files; ARC-073's grouping
and MM-057 stay with them, or a migration drops `is_raw_conversion` and they show as photos of
their own.
