# 0065. Video edits are drawn by one custom video composition

- Status: accepted
- Date: 2026-11-29

## Context and problem

Issue tonimelisma/Otos#7 brings the photo edit recipe (ADR 0036) to videos: the same
adjustments, turns, flips and crop, plus the trim videos already have (APP-050). An edit has to
look the same wherever the video is — the loupe's player, the grid's poster, a file handed over
(ADR 0037) or exported (ADR 0038) — and a video's edit has to change in the same way a photo's
does for the same recipe (APP-099). The source's dynamic range must survive: an HLG video's edit
stays HLG, an SDR video's SDR.

## Decision drivers

- One implementation of the recipe for stills and video frames, so they cannot drift.
- Turns and crops change the picture's size, which the composition's render size must follow.
- HDR sources keep values above reference white through the filters.
- A new recipe (a slider moved) must reach the player at once, without reloading the video.

## Considered options

### `AVVideoComposition(applyingFiltersTo:applier:)`, Core Image filters per frame

- Good: Apple's own Core Image path, a few lines.
- Bad: the composition keeps the source's render size, so a turn or a crop cannot be drawn; the
  asynchronous initializer loads the asset each time, so a new recipe is not instant.
- Failure modes: a turned or cropped video drawn into the original frame, letterboxed or cut.

### A custom `AVVideoCompositing` that reads the recipe from its instruction (chosen)

- Good: the render size is the recipe's geometry; the compositor runs `ImageRenderer.applyingRecipe`,
  the chain a decoded still runs; built synchronously from track facts read once
  (`VideoTrackFacts`), so a player takes a new composition per change; the configuration carries
  the source's color primaries, transfer function and matrix, and the compositor takes half-float
  and 10-bit frames, so HLG stays HLG (measured on a camera's 4K HLG clip: frames HLG at 16 bits,
  a 3 s export in 2.2 s that stays HLG).
- Bad: more code than the filter-based composition; the compositor applies the track's preferred
  transform itself. That transform is written in AVFoundation's top-left-origin space and Core
  Image's origin is the bottom left, so the compositor applies it between two vertical flips
  (`VideoEditComposition.uprightTransform`); applied directly, a quarter turn — every phone clip
  held upright — comes out a half turn wrong (issue #35).
- Failure modes: a frame the compositor cannot render fails that request and is logged
  (`op=video.compose phase=noFrame`).

### Rendering edited videos ahead of time into new files

- Good: playback of an edited video is as cheap as an unedited one.
- Bad: an encode per edit, files Otos would own and have to keep, and nothing to show until it
  ends; issue #7 decided that encoding happens only when a file is handed over or exported.

## Decision

A custom compositor (`VideoEditCompositor`) whose instruction carries the recipe, made by one
owner (`VideoEditComposition`) and handed to every consumer: the loupe's player item, the poster
frame's `AVAssetImageGenerator`, and the `AVAssetExportSession` of a hand-off or an export. A
recipe that changes no pixel has no composition, and a trimmed-only video is still copied by
passthrough.

An edited video's poster — its thumbnail and preview — is the first frame of its trimmed range
drawn through its edit. An unedited video's stays QuickLook's, so an edit that only trims, and
every unedited video, keep the poster they have; QuickLook does not document which frame it
takes, so the edited poster names its own.

A re-encode is HEVC at the highest-quality preset for an HEVC or HDR source and H.264 otherwise:
the smallest choice that keeps the source's dynamic range. Matching the source's codec, bit rate
and container exactly, and Dolby Vision for HLG, belong to the "Edited video export" increment of
issue #7.

## Consequences

- Every place a video is drawn or written asks `VideoEditComposition` and nothing else; a new
  control in the recipe reaches video frames by reaching `ImageRenderer.applyingRecipe`.
- A video's products are owed when its edit changes pixels (APP-099) and stay current when it
  only trims (APP-050), so enrichment downloads a video again only for an edit that changes how
  it looks.
- The player's composition is rebuilt per saved edit; live edits in the panel use the same call.

## Confirmation

`VideoEditCompositionTests` (APP-099) on generated SDR and HLG clips; `VideoTrimTests` for the
products rule; `HandOffTests` for the hand-off form.
