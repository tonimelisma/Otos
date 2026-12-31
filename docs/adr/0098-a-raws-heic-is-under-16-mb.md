# 0098. A RAW's HEIC is made to fit under 16 MB

- Status: accepted; supersedes the size of the map [0093](0093-a-raws-hdr-is-apples-default.md)
  gives, in the HEICs Otos writes for other apps and as conversions
- Date: 2026-12-30

## Context and problem

Messaging apps' web clients refuse photos over about 16 MB. Of 862 HEICs Otos converted from 26 MP
RAWs, 22% were larger, up to 30.6 MB, while the camera's own and an iPhone's nearly all fit. A HEIC
that another app refuses fails at what it was written for. Serves APP-114, APP-012 and
MED-007.

## Decision drivers

- 99% of a 26 MP camera's HEICs under 16 MB.
- The same HDR look, to the eye.
- One rule for every photo, with no setting.

## Considered options

### Half the map's width and height, at quality 0.88 (chosen)

- Good: 1 of 421 files is still 16 MB, and a typical one falls from about 15 MB to 8.
- Good: the map is the size an iPhone writes.
- Bad: the sharpest small highlights are softer when looked at closely.
- Failure modes: a halving the graphics processor gives up is tried once more, and then the file
  fails as any whose HDR was not rendered does.

### Lower quality alone

- Good: the map keeps every pixel.
- Bad: the map alone is 10 to 13 MB in the largest files and does not follow the quality: even at 0.6,
  3% are over.

### Half the map at 0.90, or at 0.86

- Bad: at 0.90 only 97% fit. At 0.86 all do, for a picture encoded lower in every file to win the
  one in 400.

### Encode again until the file fits

- Good: every file fits.
- Bad: seconds more for the largest, and a quality that differs from photo to photo.

### Half the map wherever a RAW is rendered

- Bad: changes previews and the Edit pane, which have no size to save.

## Decision

- **One owner writes every still for a copy, a share or a conversion**: `MediaFileWriter.writeStill`,
  at `RAWHandOffFormat.quality`.
- **A HEIC is written at 0.88, with a map at most half the picture's width and height**
  (`ImageRenderer.halvedGain`). A map that is that size already, an HDR file's, is written as it is.
- **A JPEG is unchanged**: 0.92 and the map whole. So is an export, whose quality is the person's.
- **Rendering is unchanged**: previews, the loupe and the Edit pane keep the whole map.

## Consequences

- HEICs written before stay as they are. One is smaller once its RAW is converted again.
- Cameras of more than 26 MP can still pass 16 MB.
- `op=still.write` says each file's size, quality and map, so the share over 16 MB can be read from
  a diagnostics export.

## Confirmation

`HDRLookTests.aRAWsHEICHoldsAMapOfHalfItsSize` and `aStillIsWrittenAtItsFormatsQuality` (APP-114).
Measurements: `docs/research/2026-12-30-heic-size-under-16-mb.md`.

## Retirement proof

The apps people send photos with take files of 32 MB.

## Reversal plan

Give `RAWHandOffFormat.heif` 0.92 and write `rendered.hdr` whole. Files already written stay.
