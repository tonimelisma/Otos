# 0075. One Auto, Lightroom style

- Status: accepted; extended to camera HDR and log video by [0076](0076-camera-video-auto-sets-the-sliders.md),
  and with a second Auto for RAWs, Vivid, by [0088](0088-two-autos-for-raw-photos.md);
  RAWs and videos have a setting each by [0090](0090-raw-settings-in-one-tab.md)
- Date: 2026-12-01

## Context and problem

ADR 0073 drew a RAW with Apple's Auto as a hidden layer under sliders left at zero, behind a
Settings switch and a per-photo `Default Look` checkbox, while the Auto button fitted the sliders
to the same Apple Auto. Two routes led to one picture. The owner decided (2026-12-01, issue #37):
"no we will not have two fucking ways of getting to the same photo. there will be one auto
button, which works like lightroom's." Lightroom's Auto sets the visible Light and Color sliders,
which the person sees and edits (Adobe, *Apply auto settings*); Lightroom Classic's Raw Defaults
can apply Auto Settings to raw photos as they are imported (Adobe, *Raw Defaults*). This record
decides how Otos applies its one Auto by default, what turns it off for one photo and for the
library, and what becomes of ADR 0073's layer. Camera video joins it in a later increment, when
draft PR #60's rendering stage (ADR 0074, not merged) becomes Auto's computation for camera
video; ADR 0074 is marked superseded in that PR. Requirements: APP-105, APP-108, APP-109.

## Decision drivers

- One Auto: a photo's look is the slider values the person sees; nothing renders under them.
- Processed by default, as Lightroom Classic's Raw Defaults with Auto Settings, for every
  library, including one that exists before the setting does (Otos has no import moment for a
  folder it watches).
- The person's work is never overwritten: an edit, a reverted photo, a photo they changed after
  Auto.
- The setting can be turned off for the whole library (the owner's wish when ADR 0073 was
  decided).
- The grid never blanks a painted thumbnail (ADR 0006).
- No second implementation of Auto, and room for camera video as another kind.

## Considered options

### Auto's values written into the recipe by enrichment, provenance kept (chosen)

- Good: one Auto, the Edit pane's own reading (`LiveEditRenderer.autoAdjustment` with no edit);
  the values are the recipe, so the grid, the loupe, the Edit pane, hand-offs and exports draw
  them like any edit; Revert to Original is the per-photo off with no new control; the catalog
  knows which recipes Auto wrote and nobody changed since (`default_auto_revision`), so turning
  the setting off takes back exactly those.
- Bad: every RAW's first enrichment reads Auto: 1.2 s more per RAW measured on generated 24 MP
  DNGs, an estimated 2–2.5 s on camera RAWs (`docs/research/2026-12-01-default-auto-cost.md`);
  every existing RAW is drawn again once.
- Failure modes: Auto cannot be read for a RAW the renderer can still draw: it is drawn as shot,
  keeps no recipe and logs `op=enrichment.defaultAuto phase=failed`; it gets Auto the next time
  the setting is turned on.

### Lightroom Classic's rule exactly: the switch governs only photos not yet processed

- Good: the simplest switch; Lightroom never revisits imported photos when Raw Defaults change.
- Bad: turning the switch off would change nothing a person can see once the library has been
  processed, since Otos has no import step: every RAW in the library is processed on the first
  launch. The owner asked that the processing can be turned off.

### Keep ADR 0073's layer and make Auto fit on top of it

- Bad: two routes to one picture, the thing the owner rejected.

### Apply Auto in the window when a RAW is shown, not in enrichment

- Bad: the grid would show thumbnails without Auto until each photo was opened; a thumbnail and
  the loupe would disagree.

## Decision

**One Auto.** Auto (ADR 0068) is the one way a photo gets Apple's look: it sets the visible
sliders. ADR 0073's layer is deleted: `ImageRenderer.applying(look:)` and the look's reading,
`EditRecipe.defaultLook`, the Edit pane's checkbox, `DefaultLook.resolved` and the setting
threaded through every renderer. Auto starts from Apple's own amounts again, as before ADR 0073.

**Applied by default.** Settings ▸ General ▸ `Apply Auto to unedited RAW photos`, on by default,
held by the catalog (v88 renames ADR 0073's `default_look` row to `default_auto`, its value
kept). While it is on, enrichment applies Auto to every RAW with no recipe saved when it renders
it: `LiveEditRenderer.defaultAuto`, a second instance of the Edit pane's renderer on a utility
queue of its own, opens the RAW, reads Auto exactly as the Edit pane reads an unedited photo and
lets it go in one turn of the actor; the RAW is then rendered with those values on the background
lane. The result carries the values, and the catalog writes them as the photo's recipe under its
next revision, in the write that applies the rendering, only while the photo still has no recipe
and the setting is still on (`EnrichmentResultEdit.rendering`); `default_auto_revision` names the
revision Auto wrote. Which items Auto covers is one place (`DefaultAuto.covers`, `coveredSQL`):
RAW photos now, camera video later.

**Revert to Original is the per-photo off.** It saves the neutral recipe, so the photo is edited
(reverted) and Auto is never applied to it again.

**Turning the setting off takes back what it applied.** Every recipe Auto wrote that nobody has
saved over (`default_auto_revision = edit_revision`) is removed under the photo's next revision
and its rendering released; a photo anyone edited, or reverted, keeps its recipe. Turning it on
releases every rendered RAW with no recipe, so enrichment applies Auto to it. This departs from
Lightroom Classic, whose Raw Defaults change only later imports: Otos processes a whole library
at once and has no later import of a watched folder, so a switch that only governed the future
would do nothing visible, and the owner asked that the processing can be turned off. Both rules
share Lightroom's principle that a default never overwrites the person's work.

**Auto's recipe is Otos's default, not the person's edit.** While unchanged it carries no edited
mark in the grid (DES-099), Photo Info says `None`, and Duplicates counts no edit for it
(`EditSQL.isAuthored`); any save over it — a slider move, Auto pressed, Revert to Original —
makes it the person's.

**The Edit pane.** A pane showing an unedited RAW when Auto lands takes Auto's values as its
saved recipe and draft, while it holds nothing of its own (no change, no save in flight, no Auto
reading), so it never saves over Auto from zero.

**The grid.** A RAW's current thumbnail stays until the rendering with Auto's values replaces it
(ADR 0006): the release clears only the rendering stamp.

**Migration (v88).** Smallest correct: a RAW whose only change was the look becomes, or stays, a
RAW with no recipe, which enrichment then processes; no fit runs at launch. Every RAW drawn with
the look (no recipe, or a recipe without a look of its own, while the setting was on) is
released. A recipe naming `defaultLook: false` loses the member and stays (reverted, its
rendering unchanged); `true` alone becomes no recipe under the next revision; `true` with other
edits keeps them and is drawn again without the look. A RAW the person edited on top of the look
keeps its slider values, now without the look under them: those values were chosen against a
look that no longer exists, and nothing can refit them without the person (press Auto again).

## Consequences

- A RAW's first enrichment costs one Auto reading more (a development at the preview's size and
  the fit's ten or so small developments): 1.2 s on generated DNGs, an estimated 2–2.5 s on camera
  RAWs. The first launch after the update reads Auto once for every RAW Otos renders, in the
  background, one reading at a time beside the render lane: about 6,500 on the reference library's
  shape, about 2–4.5 h of added background work; v88 itself costs 364 ms at launch
  (`docs/research/2026-12-01-default-auto-cost.md`).
- What is read from a RAW's thumbnail or preview (render signatures, search embeddings and text,
  descriptions, faces) is owed again once it is drawn with Auto, as after any new rendering.
- `EditedMediaItem`, `PreviewImageLoader`, `LiveEditRenderer.render` and `ImageRenderer.render`
  take only the recipe again.
- A `RenderingEdit` names the row's edit revision even when no recipe is saved, so a photo whose
  recipe was taken back is rendered at its current revision and the rendering applies.

## Confirmation

- `DefaultAutoTests`: an unedited RAW gets the Edit pane's Auto as its recipe, in the write that
  applies its rendering, with no edited mark (APP-108); Auto is read only for an unedited RAW
  while the setting is on, and a failed reading leaves the photo as shot (APP-108, APP-109); a
  rendering decided under the old setting, or Auto landing on a photo edited meanwhile, is
  refused (APP-109); turning the setting off takes back only untouched Auto, on releases unedited
  RAWs and never a reverted one (APP-108, APP-109); the Edit pane takes Auto when it lands, and
  Revert to Original keeps it off (APP-108).
- `CatalogStoreSchemaMigrationTests` (APP-109): v88 with the look on and off.
  `CatalogMigrationFreezeTests` freezes it.
- The deterministic twin of the cost, in `DefaultAutoTests`: one Auto reading per unedited RAW
  and none for any other item, and a reading of at most 20 small developments (the fit's measured
  median is 14, ADR 0068).

## Retirement proof

Camera video's Auto (draft PR #60) extends `DefaultAuto.covers` and the Settings label; a look
picker (Lightroom's profiles) would be a new decision about what sits under the sliders.

## Reversal plan

Turning the setting off takes Auto back from every untouched photo already. Removing the feature
is a migration that drops `default_auto` and `default_auto_revision` after taking back untouched
recipes, and deletes the enrichment branch and the toggle: a day's work.
