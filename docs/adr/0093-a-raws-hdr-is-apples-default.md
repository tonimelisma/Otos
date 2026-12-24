# 0093. A RAW's HDR is Apple's default rendering of it

- Status: accepted
- Date: 2026-12-23

## Context and problem

ADR 0087 lit RAWs by a curve of Otos's own: every tone lifted as the median of 139 iPhone 18 Pro
photos is, whatever camera took the RAW, with a gain map half the picture's size. No RAW was ever
compared with an iPhone's photo of the same scene, and the picture was no longer what the RAW
holds. Serves APP-114 and ENR-041.

## Decision drivers

- The RAW's own light, not a guess about it.
- What the platform does by default, unless there is a reason not to.
- The SDR picture never changes.

## Considered options

### Apple's own HDR rendering of the RAW, with the map Core Image writes (chosen)

- Good: only light the RAW recorded is shown brighter; nothing of Otos's own to tune, and Apple's
  improvements arrive with macOS.
- Good: the map is the picture's own size, for the same develop time as half of it.
- Bad: tones below the highlights are not lifted, so a RAW beside an iPhone's photo is flatter.
- Bad: a full-size map holds four times the pixels of a half-size one.
- Failure modes: a gain that cannot be made leaves the photo in SDR, and is logged.

### The iPhone's curve (ADR 0087)

- Good: midtones as bright as an iPhone photo's.
- Bad: one phone's median on every camera's RAW.

### The iPhone's curve alone, with no second develop

- Good: 0.03 s in place of about 3.5 s.
- Bad: loses the light above white, which is what a RAW has to show: up to 2 stops in the
  brightest spots.

### The second develop at half size

- Good: about 1.4 s less for each conversion.
- Bad: the decoder renders another picture at that size: off by up to 0.5 stops in the worst 1 %
  of one of five photos.

## Decision

- **A RAW's gain is the ratio of two of Apple's renderings of it**, in stops of luminance: the
  develop with its highlights kept above white (`extendedDynamicRangeAmount` 1) over the SDR
  picture (`HDRLook.recorded`, `ImageRenderer.rawGain`). Both go through the same edit.
- **The map is the picture's size, and its 255 is the brightest the photo gets**
  (`GainMap.measured`), as Core Image's own writer makes it. A screen shows a photo by its headroom,
  so a fixed one the photo never reaches would dim it. The gain is drawn once at 16 bits and scaled,
  since drawing it again develops the RAW again.
- **A gain that never reaches an eighth of a stop is none**: the SDR picture's rounding to 8 bits
  alone reads as up to 0.07 stops just above black. The RAW is then SDR.
- **A dark tone has no gain** (`HDRLook.rawDark`): none where the SDR picture's brightest channel is
  under 0.1, all of it from 0.25 on. The decoder corrects the lens in each develop by itself, so the
  two can sit a pixel apart, and a dark leaf is then compared with the bright rock beside it: one
  such pixel gave a photo a peak of 228 times white, and the map's 255 with it. The decoder puts no
  light above white in tones this dark, even with Highlights at -100. Turning its lens correction
  off, or aligning the two, would change the picture or guess at what the decoder did.
- **Vivid's is made the same way** (ADR 0088), through Vivid's own sliders. It was first left at the
  1.22 times white of the camera's Vivid pictures, but those are SDR: that number is the room their
  video range leaves above white, not a look in HDR. Six RAWs with Vivid reach 1.9 to 4.3 times
  white, and clouds that are plain white in SDR show their detail.
- **Files that are HDR themselves are unchanged**: their own HDR, on a map of half their size.
- **Previews stored before** are owed their HDR again (v100, v101 for Vivid's, and v102 for the
  dark tones), and `PreviewHDRRefresher` renders them from originals already on the Mac.

## Consequences

- A RAW's preview shows the look of ADR 0087 until it is rendered again; a cloud-only RAW's does
  until its original is on the Mac. A RAW converted before keeps the look its file was written with.
- The RAWs of a library are developed again once, one at a time on the background lane, behind
  conversions.

## Confirmation

`HDRLookTests` (a RAW's own light, a dark RAW, a dark tone beside a bright one, the map against
Core Image's), `ColorGradeTests` (Vivid), `PreviewHDRRefresherTests` (a RAW that loses its HDR) and `CatalogStoreSchemaMigrationTests`
(v100, v101, v102). Measurements: `docs/research/2026-12-23-raw-hdr-default.md`.

## Retirement proof

A Core Image call that returns the gain map of a RAW's develop without a second one.

## Reversal plan

Restore ADR 0087's kernel in `HDRLook` and owe the RAWs their previews again.
