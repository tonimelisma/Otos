# 0071. The source stage decides what a video's recording is, and the Source line overrides it

- Status: accepted
- Date: 2026-11-30

## Context and problem

The owner decided (2026-11-30, issue #37, `docs/research/2026-11-30-hlg-video-rendering.md`)
that video gets a rendering stage for a camera's neutral HLG, that phone HDR is finished and
skips it, and that the Edit pane's Log line becomes one Source line naming what the source stage
decided — a log encoding, neutral HLG or finished — with a menu to override it. Until now Otos
knew only whether a clip was log (ADR 0066), and Auto's "no tone change" rule asked the track
for Dolby Vision directly (ADR 0068). This record decides how a clip's source is detected, how
the override is stored, and what each source does today (APP-104, APP-105, APP-106).

## Decision drivers

- Only file facts: the recorded log encoding, the transfer function, Dolby Vision, the recorded
  make. No guess from the picture (ADR 0066 rejected that for log).
- One owner of the decision, used by every surface that draws or reads a video (player, poster,
  Edit pane frame, Auto, export).
- The recipe stores only the person's override; Automatic is its absence.
- No compatibility shim: an old recipe is migrated, not decoded two ways.
- Small rules, documented, overridable: a wrong detection is one menu choice away.

## Considered options

### Detection: phone makers by the recorded make

- Good: a phone finishes every HDR clip it records, and its make is in the file
  (`com.apple.quicktime.make` `Apple`, read by MediaMetadata as `Camera.make`). A short list —
  makers of phones and no cameras — is exact for them.
- Bad: a maker missing from the list, or a file without a make, reads as a camera's.
- Failure modes: a phone's HLG without Dolby Vision from an unlisted maker shows `Neutral HLG`
  and Auto lifts it; one choice of `Finished` fixes it.

### Detection: Dolby Vision alone (as ADR 0068)

- Bad: phone HDR that lost its Dolby Vision (re-saved by another app, or from an Android phone
  that writes plain HLG) would be read as neutral camera HLG. The owner named phones, not
  Dolby Vision. Kept as one of the rules, not the only one.

### Detection: phone models by the recorded model

- Bad: a list of models grows with every release; the make says the same thing. Rejected.

### PQ: finished, neutral or SDR

- Finished (chosen): BT.2100 defines PQ as display-referred — its code values are display light,
  so a PQ clip is already rendered for a display, as Dolby Vision is. HLG is scene-referred.
- Neutral: the research's pipeline lists a PQ-to-neutral-HLG conversion as part of stage 2, but
  nothing converts PQ today, so calling it `Neutral HLG` would be false. Rejected for now.
- SDR: false. Rejected.

### The override: a new enum replacing `LogEncodingChoice`, migrated in the catalog

- Good: one field, `source`, holds every override; the old `none` (the person's "not log" on a
  camera file) becomes `neutral` and an encoding stays an encoding, so no clip is drawn
  differently.
- Bad: a catalog schema migration (v86) that rewrites stored JSON.

### The override: keep `logEncoding` and add a second field

- Bad: two fields that can disagree (`logEncoding: none` with `source: finished`), and the old
  name stays forever. Rejected: no shims.

## Decision

`VideoSource` (`OtosKit/Models/VideoSource.swift`) is the source stage: `log(LogEncoding)`,
`neutral`, `finished` or `sdr`. `VideoSource.detected` decides it from a clip's facts, in order:
a recorded log encoding is that encoding; a clip neither HLG nor PQ is SDR; HDR carrying Dolby
Vision, PQ, or from a phone maker (Apple, Google, Samsung, Xiaomi, Huawei, Honor, OnePlus, OPPO,
vivo, Motorola; the make trimmed and lowercased) is finished; any other HLG is neutral. Sony
makes phones and cameras, and stays a camera.

`VideoTrackFacts` reads the facts once (the make in the same MediaMetadata read as the log
encoding) and answers `detectedSource` and `source(_:)`, the detection with the recipe's
override. `EditRecipe.source: VideoSourceChoice?` stores the override as one string —
`neutral`, `finished`, or a log encoding's identifiers — nil for Automatic. There is no SDR
override.

What each source does now:
- `log`: `LogConversion` converts it to HLG, exactly as ADR 0066 decided.
- `finished`: Auto makes no tone change (ADR 0068's rule, now asked of the source).
- `neutral`: drawn as recorded and fitted by Auto. The look stage below the sliders is a later
  increment of #37; it plugs in where `VideoSource.neutral` is decided.
- `sdr`: drawn as recorded; Auto fits Apple's Auto.

v86 (`v86_video_source_choice`) rewrites each stored recipe's `"logEncoding":X` member into
`"source":Y` at its sorted place, Y `"neutral"` for `"none"` and X otherwise, by text, so the
recipe stays in the form the Store writes (sorted keys, the encoder's own numbers) and saving the
same edit again is no change.

## Consequences

- This supersedes ADR 0066's override (`LogEncodingChoice`, the Log line's None) and ADR 0068's
  Dolby Vision test for Auto; their other decisions stand.
- Every place that resolved `LogConversion(recorded:choice:)` now resolves the source and asks
  `LogConversion(_ source:)`.
- `op=edit.auto` logs `source=` and `sourceChosen=`, and its rule is `finished` where it was
  `dolbyVisionGraded`; `op=edit.source phase=chosen` logs an override.
- A camera's PQ clip without Dolby Vision, which Auto fitted before, is now Finished and gets no
  tone change; the Source line's Neutral HLG lets Auto fit it again.
- Adding a phone maker is one entry in `phoneMakers` and a line in APP-106.

## Confirmation

- `VideoSourceTests` (APP-104, APP-106): detection for every category from facts and from
  generated clips (camera HLG, Dolby Vision, an `Apple` make, SDR, Sony log); the override's
  round trip; the menu's mapping; the names; the Source line driving the player and saving one
  step.
- `AutoAdjustmentTests` (APP-105): a finished clip is left as it is; overrides decide both ways.
- `CatalogStoreSchemaMigrationTests` (APP-104): v86 rewrites `none` and an encoding into the
  Store's form and leaves other rows alone. `CatalogMigrationFreezeTests` freezes it.

## Retirement proof

A look stage that renders every source from one model (for example a learned rendering that
needs no detection), shown on the reference clips and on phone clips with and without Dolby
Vision, would retire the categories.

## Reversal plan

A new migration maps `source` back (`neutral` to `none`, `finished` dropped) and the Log line
returns; Auto's rule goes back to asking for Dolby Vision. Both are a day's work.
