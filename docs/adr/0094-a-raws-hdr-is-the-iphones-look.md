# 0094. A RAW's HDR is the iPhone's look

- Status: accepted; supersedes [0093](0093-a-raws-hdr-is-apples-default.md)'s look, and keeps its map
- Date: 2026-12-23

## Context and problem

Under ADR 0093 a RAW's HDR was Apple's default rendering of it, which brightens only the light above
white. Most photos hold next to none: of eight RAWs with Vivid, seven had under 1 % of their pixels
lit by half a stop or more, and two had no HDR at all, so on an HDR screen they looked as they do in
SDR. An iPhone's photo is lifted in most of its tones. And the decoder corrects the lens in each of
a RAW's two develops by itself, so the two can sit a pixel apart: a dark leaf compared with the
bright rock beside it gave a photo a peak of 228 times white. Serves APP-114, APP-116 and ENR-041.

## Decision drivers

- HDR that is seen in an ordinary photo, as an iPhone's is.
- The SDR picture never changes.
- One look for every RAW, with nothing to choose.

## Considered options

### The iPhone's curve over the RAW's picture, and the RAW's own highlights (chosen)

- Good: the same eight RAWs have 26 to 70 % of their pixels lifted by half a stop or more. The owner
  compared two of them with ADR 0093's look on an HDR screen and chose this.
- Bad: a lifted midtone is a look, not light the RAW recorded above white; the curve is one phone's.
- Failure modes: a gain that cannot be made leaves the photo in SDR, and is logged.

### Apple's default rendering (ADR 0093)

- Good: only recorded light is brighter; nothing of Otos's own to tune.
- Bad: no difference to be seen in most photos.

### The iPhone's look for Vivid alone

- Bad: two rules where one does, and switching Auto would change how bright a photo is in HDR.

## Decision

- **Every RAW, with either Auto, an edit or none, has one look** (`HDRLook.developed`), over its own
  finished SDR picture. Each tone is lifted by the median curve of 139 iPhone 18 Pro photos
  (`docs/research/2026-12-16-iphone-hdr-look.md`): a quarter stop in the shadows, a stop at white.
  Where the same develop with its highlights kept above white is brighter, that is shown. Past 2.5
  times white it bends toward 4.6.
- **The decoder's highlights are not looked at in a dark tone** (`HDRLook.rawDark`): not where the
  SDR picture's brightest channel is under 0.1, in full from 0.25 on. The decoder puts no light above
  white in tones this dark, even with Highlights at -100, so what is there is a neighbour's.
  Turning its lens correction off, or aligning the two develops, would change the picture or guess
  at what the decoder did.
- **The map stays ADR 0093's**: the picture's own size, its 255 the brightest the photo gets
  (`GainMap.measured`), and none under an eighth of a stop.
- **Files that are HDR themselves are unchanged**: their own HDR.
- **Previews stored before** are owed their HDR again (v102), and `PreviewHDRRefresher` renders them
  from originals already on the Mac.

## Consequences

- Every RAW but one near black is brighter on an HDR screen than on another; on an SDR screen
  nothing changes.
- A RAW's preview shows the look it was stored with until it is rendered again; a cloud-only RAW's
  does until its original is on the Mac. A RAW converted before keeps the look its file was written
  with.

## Confirmation

`HDRLookTests` (the curve, a RAW in the renderer and the Edit pane, a dark tone beside a bright one,
a RAW near black), `ColorGradeTests` (Vivid), `PreviewHDRRefresherTests` and
`CatalogStoreSchemaMigrationTests` (v102). Measurements: `docs/research/2026-12-23-raw-hdr-default.md`.

## Retirement proof

An Apple decoder that renders a RAW's HDR as an iPhone renders its own photos.

## Reversal plan

Make `ImageRenderer.rawGain` use `HDRLook.recorded` again and owe the RAWs their previews.
