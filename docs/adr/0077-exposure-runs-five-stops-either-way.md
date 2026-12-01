# 0077. Exposure runs −5…+5 stops, Lightroom's range

- Status: accepted
- Date: 2026-12-01

## Context and problem

Exposure ran −4…+4 stops for every picture (ADR 0036). Camera video Auto (ADR 0076, APP-110)
sets Exposure to 1.2 · log2 of its plan's gain, and two clips of the reference set ask more than
+4: the high-contrast clip +4.54 and the backlit one +4.38. Auto held them at +4 and Brightness
carried the rest, so their brightest tones sat about 0.15 stops under the look's (p99 769 against
859 cd/m² on the backlit clip; issue #71). Lightroom, the reference idiom for Otos's controls,
runs Exposure −5…+5. APP-046, APP-105, APP-109, APP-110.

## Decision drivers

- Lightroom is the reference idiom for a control's range and meaning (owner).
- One range for every picture: a still, a RAW and a video frame share the panel's slider and
  Auto's search.
- The slider keeps its meaning in stops.
- Auto's values written by default (ADR 0075) stay what the Edit pane's Auto reads.

## Considered options

### Widen Exposure to −5…+5 for every picture

- Good: Lightroom's range; camera Auto draws the plan's exposure on every reference clip; one
  number serves the slider, its keyboard steps and Auto's search.
- Bad: the slider's travel per stop shrinks by a fifth.
- Failure modes: a pipeline that held its own limit at ±4 would draw +5 as +4; the tests hold
  each pipeline to a stop past ±4 (below).

### Leave ±4; Brightness carries the rest

- Good: nothing changes.
- Bad: the brightest-lifted clips keep highlights under the look's; Otos's Exposure stays
  narrower than Lightroom's.
- Failure modes: the user's own +4.5 can't be set.

### Widen only for video

- Good: a still's slider keeps its travel.
- Bad: two ranges for one control, a second owner of the same fact; Lightroom's photo Exposure
  runs ±5 too.

## Decision

Exposure runs −5…+5 stops for every picture (`EditControl.exposureRange`), the slider's range and
Auto's search range alike (`AutoAdjustmentFit.Slider.range` reads it). Its meaning is unchanged:
`CIExposureAdjust`'s plain gain for an SDR still, `LuminanceCurve`'s gain with the white kept on
the peak for an HDR picture, `CIRAWFilter.exposure` for a RAW, which acts past ±4 as it does
inside (from +4 to +5 on a dark flat scene it brightens by 1.34 stops where +3 to +4 brightened by
1.49: the RAW pipeline's tone shaping, not a limit). The keyboard step stays 0.05 stop, the value
is shown to two decimals, and a recipe needs no new field.

**Migration (v90).** Auto's search treats a range only at its ends: a recipe Auto wrote inside
±4 is what the search finds with ±5 too (measured: the 31 reference RAWs' fits and eight of ten
camera clips' are unchanged). A recipe Auto wrote at ±4 is where the search was held. While Apply
Auto is on, every recipe Auto wrote that nobody saved over whose Exposure is ±4 is taken back
under its next revision with its rendering released, so enrichment reads Auto again with the
whole range. A recipe saved over Auto, and anyone's own ±4, keep theirs.

## Consequences

- Camera Auto sets the high-contrast and backlit reference clips' Exposure to +4.54 and +4.38;
  `docs/research/2026-12-01-exposure-range-and-photo-auto.md` has their ΔE_ITP and p99.
- The Edit pane's Exposure slider spans ten stops; a drag moves a fifth less per point.
- v90 owes a new Auto reading only to items Auto held at ±4.

## Confirmation

- `CatalogStoreEditRecipeTests.controlsClampToTheirRangeAndSnapToTheirStep` (APP-046): the range
  is −5…+5 for a still, a RAW and a video, a value clamps to ±5 and snaps to 0.05.
- `EditRenderingTests.exposureIsInStopsToFiveEitherWay` (APP-046): +5 is a stop over +4 and −5 a
  stop under −4 on an SDR still and an HDR frame, and a RAW's step from 4 to 5 is its step from 3
  to 4 within a quarter stop.
- `AutoAdjustmentTests.theFitSearchesExposureToFiveStops` (APP-105) and
  `CameraAutoTests.thePlanBecomesTheSliders` (APP-110): Auto finds and sets values past +4.
- `CatalogStoreSchemaMigrationTests.theExposureRangeMigrationRereadsAutoAtTheOldEnd` (APP-109).

## Retirement proof

A reference that Lightroom's range is not the idiom for Otos's Exposure, or a pipeline that
cannot draw ±5 in stops.

## Reversal plan

Narrow `EditControl.exposureRange`; a migration takes back Auto recipes past the new end, as v90
does, and clamps any person's own values there or keeps them as stored (the renderer draws any
value).
