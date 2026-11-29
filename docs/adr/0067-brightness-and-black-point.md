# 0067. Brightness and Black Point

- Status: accepted
- Date: 2026-11-29

## Context and problem

Issue tonimelisma/Otos#7 names the adjustments after iPhone Photos, which has Brightness and Black
Point; Otos had neither (APP-101). Apple publishes no formula for either. The Auto increment of #7
writes Apple's `CIImage.autoAdjustmentFilters()` result into Otos's sliders, and Apple's result
includes a five-point `CIToneCurve` that Exposure, Contrast, Highlights and Shadows reproduce only
approximately.

## Decision drivers

- Behave as the names promise: Brightness moves the midtones, Black Point deepens the blacks.
- Let the sliders reproduce Apple's Auto closely (#7's Auto).
- One implementation for photos and video frames (`ImageRenderer.applying`, ADR 0065).

## Considered options

### `CIColorControls` brightness (an added offset) and a levels `CIColorMatrix`

- Good: two built-in filters.
- Bad: an offset lifts black and clips white, which is not what Photos' Brightness does.

### A midtone power curve (t^(2^(−b/100))) in linear light

- Good: what the Auto research fitted first. Measured on 31 varied RAW photos: with Brightness and
  Black Point added, Otos's sliders fitted to Apple's Auto came within mean ΔE 0.07–0.9 on photos
  where Apple applied no face balance, against up to 1.7 without them.
- Bad: a power curve's slope is unbounded at black, so +80 lifted the darkest tones of a gray
  gradient by more than 0.03 (the regression test failed on it), and in linear light the lift is
  spaced unlike the eye's.

### One `CIToneCurve`: a levels black point and a quadratic midtone bend, in sRGB tone space (chosen)

- Good: black and white stay where they are, the slope at both ends is bounded (1 ± k), the bend
  is spaced as the eye spaces tones, and `extrapolate` carries HDR values above white along the
  curve's slope; the same filter Apple's Auto uses for its tones.
- Bad: five curve points approximate the bend between them; the Auto fit is re-measured with this
  definition by the Auto increment.

## Decision

Brightness −100…+100 and Black Point 0…100, new recipe fields decoded as neutral when absent (ADR
0036, no schema change), applied after exposure and before contrast by one `CIToneCurve` between
`CILinearToSRGBToneCurve` and `CISRGBToneCurveToLinear`: points at fractions t = 0, ¼, ½, ¾ and 1 of
the range above the black point (Black Point/100 × 0.1), mapped to t + k·t·(1 − t) with
k = Brightness/100, extrapolated beyond white.

## Consequences

- Auto can set them; videos get them through `ImageRenderer.applyingRecipe`.
- A future change of the curve changes how saved edits render; it would need its own decision.

## Confirmation

`EditRenderingTests` (APP-101).
