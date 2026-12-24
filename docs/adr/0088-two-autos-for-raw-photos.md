# 0088. Two Autos for RAW photos: Normal and Vivid

- Status: accepted; the default is a RAW setting of its own, or none, by
  [0090](0090-raw-settings-in-one-tab.md)
- Date: 2026-12-17

## Context and problem

Auto sets the sliders Apple's Auto would (ADR 0068), and Otos applies it to every RAW nobody has
edited (ADR 0075). The owner also wants the look of Sony's Vivid picture, exactly, for any RAW, to
choose for one photo or for all (APP-115, APP-116).

## Decision drivers

- Looks like the camera's own full-size Vivid picture, judged by eye beside it.
- Visible sliders: nothing is drawn under them (ADR 0075).
- The same for every RAW, whoever's camera took it.
- A saved edit never changes its look.

## Considered options

### Vivid as a second Auto, in new sliders (chosen)

- Good: the person sees and moves what it did; enrichment, undo, export and Revert to Original
  already know what an Auto is.
- Bad: 42 sliders more in the panel.
- Failure modes: a kernel that does not compile draws the sections as if at 0, and is logged.

### A table of colors (a 3D LUT or a camera profile)

- Good: one step, and closer still on the rarest colors.
- Bad: a look under the sliders, which ADR 0075 removed. The owner refused it.

### The sliders Otos had

- Good: nothing new in the panel.
- Bad: they cannot reach it. No slider moves one color, and Saturation scales light, which leaves a
  pink twice as far from the camera's (`docs/research/2026-12-17-vivid-from-raw-pairs.md`).

### Values read from each photo

- Bad: the camera's look does not read the photo, and one set of values fits every RAW.

### Change what Saturation and Vibrance do

- Bad: every photo edited with them would look different. The Color Mixer has its own for all colors.

## Decision

- **Three sections** (`ColorGrade.swift`, drawn by `ColorGradeFilters`): Curve after Light's
  adjustments, Color Mixer after Color's, Calibration before everything. They are Lightroom's, and
  every photo and video has them. A recipe names one only when it is set.
- **Two kinds** (`AutoKind`). Normal is the Auto there was. Vivid is one set of values in
  `AutoKind.swift`. A recipe names the kind it came from, which the panel's menu checks.
- **The default** is one choice for RAWs beside Apply Auto in Settings, Normal until changed, held
  by the catalog. It is also what the Auto button and ⇧A use. Choosing the other switches the RAWs
  Auto was applied to that nobody has changed, as turning Apply Auto off and on would.
- **Videos keep their own Auto** (ADR 0076), and a still that is not a RAW has Normal alone: Vivid's
  values start from a plain development, and that photo is already someone's picture.
- **Vivid's white** is 1.22 times white, where the camera's picture decodes to. That picture is SDR:
  its file is in video range, which leaves room above white, and nothing in it is HDR. It says
  nothing about how bright a RAW's highlights are, so Vivid's HDR is any RAW's
  ([0094](0094-a-raws-hdr-is-the-iphones-look.md)).

## Consequences

- A RAW with Vivid is never read by Auto.
- On a screen that cannot go past white, its sunlight is plain white, as in the camera's picture there.
- Moving Curve's White changes how far above white the photo goes.
- The panel is longer; a section a person does not use folds and stays folded.

## Confirmation

- `ColorGradeTests` (APP-115, APP-116): Vivid's output against the search's, neutral sliders, each
  slider alone, and the light above white of a RAW.
- `DefaultAutoTests` (APP-116): what the default applies, switches and leaves.
- `CatalogStoreSchemaMigrationTests` (APP-116): v96.

## Retirement proof

Another set of values closer to the camera's on pairs left out of its search, or a camera whose
RAWs Vivid visibly misses.

## Reversal plan

Remove `AutoKind.vivid` and its menu and Settings rows, with a migration that takes Vivid back from
photos nobody changed, as `v89` did for Auto. The three sections can stay without it.
