# 0087. HDR photos as an iPhone makes them

- Status: accepted; a RAW's map's size superseded by
  [0093](0093-a-raws-hdr-is-apples-default.md), its look restated by
  [0094](0094-a-raws-hdr-is-the-iphones-look.md)
- Date: 2026-12-16

## Context and problem

Otos played HDR video in HDR and showed every photo in SDR: an iPhone's HEIC without the gain map
it carries, a camera's HLG HEIF tone-mapped, and a RAW, which holds more light than any of them,
clipped to 8 bits. The owner wants photos to look as they do on an iPhone, with no choices to make
(APP-114, ENR-041).

## Decision drivers

- What an iPhone does, unless there is a reason not to.
- The SDR picture of every photo stays what it is: thumbnails, the histogram, other screens.
- No original is downloaded for HDR.
- One look for RAWs, judged by eye on real photos.

## Considered options

### An SDR picture and a gain map, everywhere (chosen)

- Good: what an iPhone writes, so an export opens in HDR wherever an iPhone's photo does and in
  SDR everywhere else; the SDR picture cannot change, since the HDR is only beside it; a stored
  preview grows by a gray image of a quarter of its pixels.
- Bad: a RAW is developed twice, about 0.7 s more for each.
- Failure modes: a gain that cannot be made leaves the photo in SDR, and is logged.

### One HDR picture (10-bit HLG or PQ HEIC)

- Good: one image, no map to keep with it.
- Bad: an app that does not know HDR shows it dark or washed out, every SDR use needs a tone map
  that nobody chose, and it is not what an iPhone makes.
- Failure modes: thumbnails and other screens change for every photo.

### The decoder's own HDR for RAWs

- Good: no look of Otos's own.
- Bad: it lifts nothing below the highlights, so a RAW beside an iPhone's photo looks flat. The
  owner compared the two and chose the iPhone's curve.

### SDR photos made HDR

- Bad: there is no light above white in them to show, and an iPhone leaves them alone.

### A switch for each photo, or a choice of looks

- Bad: an iPhone has neither. Its one switch, View Full HDR, is taken.

## Decision

- **The form.** An HDR still is the SDR picture Otos had and a `GainMap`: 8-bit gray, half the
  width and height, 0 for no gain and 255 for the photo's headroom, even in stops between.
- **A RAW takes the iPhone's look** (`HDRLook.developed`). Each tone of the finished SDR picture is
  lifted by the median curve of 139 iPhone 18 Pro photos
  (`docs/research/2026-12-16-iphone-hdr-look.md`); where the same develop with its highlights kept
  above white (`extendedDynamicRangeAmount` 1) is brighter, that is shown; past 2.5 times white it
  bends toward 4.6. The second develop goes through the same edit, so an edit moves both.
- **A file that is HDR itself keeps its own** (`HDRLook.recorded`): its HDR over its SDR picture.
  With an ISO gain map the map alone is read; with Apple's older map alone, or in HDR light, the
  whole file is decoded in HDR. Whether a file is HDR is read from its header. An edit changes the
  SDR picture, and crops, turns and flips the map with it.
- **HLG and PQ stills have one SDR picture**, the one their stored preview holds: drawn into 8-bit
  Display P3 as they are decoded. An edit starts from it.
- **Stored previews** keep the map in the ISO form inside the same HEIC. **Files for others**, a
  hand-off or an export in HEIC or JPEG, carry it in the ISO form and Apple's older one, which
  needs two of an iPhone's maker notes to be read.
- **Display.** A `DisplayImage` holds the SDR picture and, for an HDR photo, a second surface in
  10-bit PQ. `PictureLayer` gives a layer the HDR one when View full HDR is on and the window's
  screen reaches past white. A screen that reaches less than the photo shows what Core Animation
  makes of it.
- **Previews stored before** are rendered again from originals already on the Mac
  (`PreviewHDRRefresher`), once, under the stamp they had, so nothing derived from a thumbnail is
  made again.

## Consequences

- Every RAW, unedited or not, is brighter on an HDR screen than before. On an SDR screen nothing
  changes.
- A photo holds two surfaces while it is shown, and the preview loader counts both.
- Migration v95 adds a column and its index: 693 ms and 667,472 bytes of write-ahead log on a
  generated catalog of the reference shape (2,357,710,848 bytes, `CatalogMigrationCostTests`).
- An account's photo shows the server's SDR preview until its original is on the Mac for work, as
  before (ADR 0046 §7).
- How a camera's RAW and an iPhone's photo of one scene compare is unmeasured.

## Confirmation

`HDRLookTests` (the curve, both map forms, each kind of HDR file, a RAW, an edit, a preview, an
export, what a layer shows) and `PreviewHDRRefresherTests`.
