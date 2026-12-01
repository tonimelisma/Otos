# 0076. Camera video Auto sets the sliders from a per-clip plan

- Status: accepted
- Date: 2026-12-01

## Context and problem

The owner decided (2026-12-01, issue #37) that Otos has one Auto, Lightroom's kind, which sets
the visible sliders (ADR 0075), and that a camera's neutral HLG and log footage are processed
by default as RAW photos are. ADR 0074 had built the camera look as a rendering stage under the
sliders (draft PR #60, never merged): a plan per clip from four frames (S2, S5–S8 of
`docs/research/2026-11-30-default-look-for-camera-hlg.md`), strong local contrast on scene
light, and the look's curve at mid slope 1.3 with a shoulder to the camera's white and the
iPhone's chroma (S3). Round 4 chose the scene key for exposure, with corrections (a night clip
never darker than the camera, a p95 cap for a lifted sky, a room read at no less than 30 lux,
the bounded lift without a recorded EV100). This record decides how that look becomes Auto's
slider values, what the slider chain needed to draw it, and how Apply Auto covers camera video.
Requirements: APP-105, APP-107, APP-108, APP-109, APP-110, APP-111.

## Decision drivers

- One Auto: a camera clip's look is the slider values the person sees; nothing renders under
  them (ADR 0075).
- The sliders draw what the owner judged: the plan's exposure and local contrast, the slope
  1.3, the shoulder and the chroma, measured as ΔE_ITP against the specification's render.
- Any HDR edit stays on the display: no slider pushes a highlight past the peak into a clip.
- One owner per kind: Finished HDR keeps its look, SDR video fits Apple's Auto, camera HDR and
  log get the plan.
- Apply Auto's bookkeeping, switch-off and Revert are ADR 0075's, extended, not a second set.

## Considered options

### The plan's numbers become sliders; the rest is fitted to the look (chosen)

- Good: the plan stays the specification's (its numbers reproduce rounds 4 and 5); Exposure,
  Highlights and Shadows are derived, not searched, so they mean what the plan meant; the fit
  only shapes the curve and colour the sliders lack an exact match for.
- Bad: the sliders are not the look's kernels, so the render differs by a few ΔE_ITP; the
  slider chain had to change (below) to get there.

### Fit every slider to the look's render

- Good: the smallest ΔE on the fit's mosaic.
- Bad: Exposure would trade against Brightness and Contrast, and Highlights against Contrast,
  so a clip's Exposure would stop being the plan's exposure; the person reading the sliders
  would see a search's compromise, not the rule the owner chose.

### Keep ADR 0074's stage under the sliders

- Bad: two routes to one picture, which the owner rejected (2026-12-01).

## Decision

**Camera Auto (`CameraAuto`, `CameraAutoPlanner`).** For a video whose source is a camera's
neutral HDR or log (`VideoAutoAdjustment.takesCameraAuto`), Auto reads four frames at 10, 35,
60 and 85 % of the trimmed range through the clip's composition with no adjustment (upright,
framed, log converted), and makes the specification's plan from them, by the scene key with the
round-5 corrections, or the bounded lift when the clip records no EV100
(`CameraExposure.rule`). The plan becomes three sliders:

- **Exposure** = 1.2 · log2 G. The plan's gain G acts on scene light; Core Image decodes HLG to
  display light through BT.2100's OOTF (system gamma 1.2), where the slider acts, so a scene gain
  G is a display gain G^1.2. Within the slider's range: ±4 stops when this was decided, ±5 since
  ADR 0077.
- **Highlights** = −100 · H · (1 − β_hi) / (1 − 0.4) and **Shadows** = 100 · S · (1 − β_lo) /
  (1 − 0.4), within ±100. The tone mapper's gain is its remap's departure from identity,
  (1 − β) times one function of the picture, and the sliders scale the gain at the region slope
  0.4 (ADR 0072), so a slider at (1 − β)/0.6 × 100 is a half at slope β
  (`CameraAutoTests.aSliderAtTheMappedStrengthIsAHalfAtItsSlope`). The camera's local contrast
  domain (σ one display stop through slope 1.3 and gamma 1.2) is the sliders' σ of one display
  stop.

Contrast, Brightness, Black Point, Vibrance and Saturation are then fitted
(`AutoAdjustmentFit`, ΔE_ITP, Contrast starting at +60, the look's slope 1.3) on a mosaic of the
four frames at 256 px, toward the plan's render through the look (`CameraAutoTarget`: S1, S4
at the plan's strengths, S3). The look's kernels are the fit's target and nothing else: no
renderer draws them. `VideoAutoAdjustment`'s HDR match is deleted; its luminance profile stays
as `LuminanceProfile` for the fit's starts and tests.

**What the slider chain needed, from evidence.** On the round-5 clips the first slider renders
were 9–21 ΔE_ITP from the look: Contrast (`CIColorControls`, a line through linear 0.5, issue
#15) could not draw a slope at grey without crushing the shadows, so Black Point went to 100 on
most clips; Exposure pushed 4–20 % of a high-contrast clip's pixels past the HLG peak (clip 8's
sky, the owner's "overblown"), where the look's shoulder kept them under it; and Highlights,
acting after the tone controls, darkened highlights the curve had already compressed. So:

- **Contrast is a curve about mid grey** (`LuminanceCurve`): the slope at grey is 1 + contrast /
  200 on luminance in stops, black stays black, and the white lands on the peak (a soft shoulder
  above 1, an expansion below), hue kept. Grey is 18 % of reference white for SDR and BT.2408's
  26/203 for HDR. This fixes #15 for every picture. Saved recipes take the new definition: a
  value cannot be translated from a line in linear light to a slope in stops, and Auto's fits
  left Contrast near zero on almost every photo (#15).
- **HDR Exposure keeps the white on the peak**: on a picture whose peak is above reference white,
  the gain bends above grey so the white lands exactly on the peak (the look's shoulder), and a
  colour whose brightest channel would pass the peak moves toward its luminance until it fits
  (gamut compression at the peak). A darkening is the plain gain; SDR Exposure is unchanged.
- **Highlights and Shadows act first**, on the picture's own light, before Exposure and the tone
  controls, as the look's local contrast acts on scene light before its curve.

With these, the sliders draw the look within 1.8–6.0 ΔE_ITP per clip (mean over four frames at
960 px; `docs/research/2026-12-01-camera-video-auto.md`), with medians within 3 % and p99 within
0.2 stops except where Exposure's ±4 clamped (clips 8 and 9; ADR 0077 widened it).

**Apply Auto covers camera video (ADR 0075 extended).** `DefaultAuto.covers` names RAWs and
videos; for a video the reading decides (`VideoAutoAdjustment.defaultAutoReading`: camera Auto
for a camera's neutral HDR or log, nil for a phone's HDR and SDR, which keep no recipe). The
values are written as ADR 0075 writes a RAW's, with `default_auto_revision`; switch-off takes
them back and Revert to Original keeps them off. The release on switch-on covers videos no phone
maker recorded (the catalog holds a video's maker, not its transfer function, so an SDR camera
video is drawn again as it was). The poster is drawn through the composition with Auto's values;
the painted thumbnail stays until it lands. Settings ▸ General's switch reads `Apply Auto to
unedited RAW photos and camera videos`. The Edit pane follows Auto landing on a video as on a
RAW.

**Migration (v89).** While Apply Auto is on: every recipe Auto wrote that nobody saved over is
taken back under its next revision, so Auto is read again on the changed chain; every rendered
video no phone maker recorded with no recipe is released, so it gets camera Auto.

## Consequences

- A camera clip's first enrichment reads camera Auto: 1.8–3.7 s per clip measured on 4K HLG on
  an M1 Pro in the test build (read 0.1–0.6 s, plan 0.9–1.8 s, fit 0.4–1.3 s); through the
  enricher, with its poster, 2.9 s median on generated 4K clips. At the reference shape that is
  at most about 1 h 50 min of background work for its 2,247 videos.
- A 4K frame with a camera Auto recipe composes in 9.6–10.0 ms (100–105 fps), within 59.94 fps's
  16.7 ms.
- v89 costs 1.5 s at launch on the reference shape (24.8 KB of log, two scans of `media_asset`),
  and owes every RAW Auto applied a new reading (ADR 0075's 1.2–2.5 s each, in the background)
  and every camera clip one camera Auto reading.
- Every edited picture's Contrast draws differently from before, and an HDR picture's Exposure
  no longer clips; photo Auto's fits shift with Contrast's and Highlights and Shadows' new place
  in the chain.
- Exposure's ±4 limited camera Auto on clips the plan lifts by more than 3.3 scene stops (clips 8
  and 9 of the reference set ask 4.5 and 4.4): Brightness carried the rest, and those clips' p99
  sat about 0.15 stops under the look's. ADR 0077 widened Exposure to ±5, which draws both.

## Confirmation

- `CameraAutoTests` (APP-110): the plan's sliders, the strength mapping against the tone mapper at
  slope β, the sliders drawing the plan's look within ΔE_ITP 5 per frame on a generated HLG clip,
  and the deterministic twin of a reading's cost; the planner's tests from ADR 0074.
- `LuminanceCurveTests` (APP-111): Contrast keeps black, white and grey and stays in 0…1 (#15);
  Contrast +60 is slope 1.3; HDR Exposure keeps the white on the peak; a colour past the peak is
  compressed toward its luminance.
- `AutoAdjustmentTests` (APP-105): camera HLG, log and a Neutral override get camera Auto;
  Finished stays as it is.
- `DefaultAutoTests` (APP-108, APP-109): an unedited camera clip gets camera Auto as its recipe
  with its poster; a phone's and an SDR clip get none; switch-on releases camera videos only.
- `CatalogStoreSchemaMigrationTests` (APP-109): v89 with the setting on and off.

## Retirement proof

A look picker (Lightroom's profiles) would decide what sits under the sliders for a camera clip
and would supersede the target here; paired iPhone and camera clips (#37) may refine the target.

## Reversal plan

Restoring ADR 0074's stage is PR #60's code; restoring `CIColorControls` contrast is one line,
which brings #15 back. Turning Apply Auto off takes camera Auto back from every untouched clip.
