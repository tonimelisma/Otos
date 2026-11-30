# 0068. Auto fits Apple's Auto into Otos's own sliders

- Status: accepted; the Dolby Vision rule is superseded by
  [ADR 0071](0071-the-source-stage-and-the-source-line.md) (a Finished source)
- Date: 2026-11-29

## Context and problem

Issue tonimelisma/Otos#7 decides one Auto for photos and videos that sets every adjustment except
straighten and crop as one undo step, with the iPhone Photos names. Two looks were compared on the
reference library's photos and videos: Apple's `CIImage.autoAdjustmentFilters()` applied as
Apple returns it, and hand-written rules; Apple's was commonly best. But Apple's filters
(`CIFaceBalance`, `CIVibrance`, a five-point `CIToneCurve`, `CIHighlightShadowAdjust`) are not
Otos's adjustments: an Auto that stored them would show sliders that do not explain the picture,
and moving a slider after Auto would throw Auto's look away. A slow fit (about 1,000 renders,
40–105 s a photo) showed Otos's own chain reproduces Apple's look within mean CIELAB ΔE 0.3–2.5
on 31 varied RAWs — the sliders can say what Apple does. Auto needs that answer in well under a
second. For HDR video, Apple's Auto is SDR-referred and lifts camera HLG clips far too little.
Serves APP-105.

## Decision drivers

- The look the owner chose: Apple's Auto, reproduced, not reinvented.
- The sliders explain the picture: Auto writes recipe values, so every later move starts from them.
- A button's latency: well under a second on the measuring Mac for a photo.
- One owner per fact: the fit renders through `ImageRenderer.applying` and the RAW's own
  development, never a copy of the chain.
- HDR clips must look like the owner's iPhone video without lifting a night to daylight.

## Considered options

### Store Apple's filters in the recipe

- Good: exact; trivial.
- Bad: a second, hidden adjustment chain beside the sliders; the panel cannot show it; the scope
  decision rules out curves.
- Failure modes: a user moves Exposure after Auto and the picture does not do what the slider says.

### Analytic translation of Apple's parameters into sliders

- Good: instant.
- Bad: measured worse (the first translation fitted a grey ramp, used another renderer and dropped
  `CIFaceBalance`); the tone curve's five image-adaptive points have no closed form in Exposure,
  Contrast and Highlights, and `CIHighlightShadowAdjust` is local.
- Failure modes: a visibly different picture from the one judged.

### Search the sliders against Apple's result through Otos's chain (chosen)

- Good: reproduces the judged look through the real chain; the result is ordinary slider values.
- Bad: a search costs renders; the RAW pipeline cannot be rerun per candidate.
- Failure modes: a local minimum leaves a visible difference; the op= line reports the fit's ΔE.

## Decision

**Photos and SDR video.** Apple's Auto is read on the frame Auto edits (the recipe's geometry, no
adjustment) at 512 px, rendered to a bitmap first (Apple renders what it is given; a RAW filter's
output would be developed again, seconds). The sliders are fitted to Apple's result by a damped
Gauss–Newton search (Levenberg–Marquardt, iteratively reweighted so it minimizes mean CIELAB ΔE)
at 128 px. Every candidate of one iteration — its central differences and three damped steps —
is laid in one image and rendered once: a render's fixed cost, not its pixels, is most of a small
candidate's. Shadows and Vibrance start at Apple's own amounts, the same filters.

**RAWs** move exposure and white balance in the RAW pipeline, which the search cannot afford per
candidate. Three stages: the sliders are searched on the as-shot development with exposure and
white balance moved as a still's; then every slider again with each candidate developed at the
fit's size, how exposure and white balance change the development measured once and again only
when a step fails; last, the sliders after development are refined on the final development.

**White balance moves only when Apple balances a face** (`CIFaceBalance`); Apple changes color
balance through nothing else. Temperature and Tint stand in for the face balance by fitting the
picture with the skin — the tenth of it the face balance changes most — carrying half the fit's
weight: on the reference set's 19 photos with a face balance that lowered the skin's mean ΔE from
2.25 to 1.72 for 1.53 → 1.65 over the whole picture.

**Videos** read 48 exact frames evenly spaced over the trimmed range; Apple's Auto is each
filter's per-input median over the frames that used it (a filter on fewer than half dropped); the
fit runs on a mosaic of nine frames.

**HDR video (HLG; PQ the same).** Histogram specification of the clip's median luminance profile at
eight percentiles toward iPhone HDR video's, anchored at the brightest one percent, with no
percentile moved more than a stop further than the anchor (the dark-scene rule). Auto fits
Exposure, Brightness and Black Point to the matched clip in ΔE_ITP: Exposure carries the curve's
level, Brightness and Black Point (ADR 0067, a tone curve that continues above white) its shape — a
camera's daylight clip comes within ΔE_ITP 1.36 of the match, against 5.93 with Exposure alone.
Contrast, Highlights and Shadows stay neutral: they added little, and Highlights up clips HDR.

**Video the camera already graded for HDR display is left alone** (owner, 2026-11-29): a clip that
carries Dolby Vision — a Dolby Vision sample entry or a `dvcC`/`dvvC`/`dvwC` box beside the HEVC one,
as every iPhone HDR clip does — gets no tone change from Auto: its recipe keeps its framing, trim
and log reading and nothing else ("iPhone videos are great as they are"). iPhone clips are only the
reference the HLG target profile is measured from. The histogram-specification lift is for ungraded
HLG, a camera's HLG at BT.2408 placement. The check is `DolbyVisionExport.carriesDolbyVision`, the
same one the Dolby Vision export asks, read once into `VideoTrackFacts`. A log clip is converted
to HLG by Otos and never carries Dolby Vision, so it always takes the match.

**One intent**: the panel's `Auto`, Photo ▸ Auto and ⇧A (Lightroom desktop's Auto Tone key) call
`EditSession.applyAuto`, which reads on the edit lane after any edit still being saved and saves
one `Auto` step; a reading for a frame no longer shown (a turn, flip, straighten, crop or trim made
meanwhile, or another photo) is dropped.

**Every other adjustment is neutral after Auto**: Auto starts from the recipe's turns, flips,
straighten, crop and trim, so pressing it gives the same result whatever was set before; Detail,
Effects and Optics, which Apple's Auto has no part in, return to their defaults.

## Consequences

- Auto is a slider edit like any other: the panel shows it, undo takes it back, a later slider
  move starts from it.
- A RAW's Auto costs a median 14 developments and 70 renders at the fit's size (at most 19 and 100),
  0.66–1.59 s median on the measuring Mac under other sessions' load; a still's none. With
  Brightness and Black Point, Auto's fit has a median ΔE 0.88 against an exhaustive eight-slider
  fit's 1.00 on the reference set (research 2026-11-29-auto).
- The fit's ΔE is in every `op=edit.auto` line, so a bad fit is visible in diagnostics.
- Brightness and Black Point (ADR 0067) are fitted for photos and videos alike; they were the
  smallest recipe addition HDR Auto needed (Exposure alone carried the match's level, every
  percentile of a camera's daylight clip within 0.42 stop, but not its shape), and ADR 0067's
  definition already continues above white. No further recipe value is needed.
- The chain's own defects shape what Auto can say: Contrast pushes shadows below black
  (tonimelisma/Otos#15), Shadows and Highlights do nothing for their first four steps
  (tonimelisma/Otos#16), Highlights up clips HDR (tonimelisma/Otos#17). Auto lives with them; fixing
  them changes what Auto chooses, not how it chooses.

## Confirmation

`AutoAdjustmentTests` and `CatalogWindowViewModelAutoTests` (APP-105): the fit recovers the sliders that made a look; a dark still
matches Apple within ΔE 1 in at most 40 renders; a RAW stand-in is fitted through its own
development within 20 developments; Auto keeps geometry and trim only; white balance moves only
for a face balance; a video's Auto is the median of its frames'; frames are sampled over the
trimmed range; a face's skin carries half the fit; the HDR match keeps a night a night; a camera's
HLG clip is lifted by Exposure, Brightness and Black Point alone; a Dolby Vision clip is left as
graded; an SDR clip is fitted to Apple's Auto; Auto from the panel
saves one `Auto` step for a photo and a video, and drops a reading for a frame turned meanwhile. The eval on the reference set is in
`docs/research/2026-11-29-auto.md`.

## Retirement proof

An Apple API that reports its Auto as photo-adjustment values in the iPhone names (as Photos'
own Auto shows them), or a chain whose filters are Apple's own, would make the fit unnecessary.

## Reversal plan

Auto writes ordinary recipe values; removing it removes `AutoAdjustment.swift`,
`VideoAutoAdjustment.swift`, the renderer's entry point and the intent. No stored data changes.
