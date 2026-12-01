# 0073. A RAW's default look is Apple's Auto under the sliders, a catalog setting with a per-photo choice

- Status: superseded by [0075](0075-one-auto-lightroom-style.md)
- Date: 2026-11-30

## Context and problem

The owner decided (2026-11-30, tracking issue #37) that RAW photos, neutral camera HLG and log
footage show a processed look by default, everywhere they appear — grid thumbnails, the loupe and
exports — without pressing Auto, with the sliders at zero on top of it, as Lightroom's profiles
sit under its sliders. It can be turned off for the whole library in Settings and for one item in
the Edit pane, and thumbnails and previews are drawn again when the Settings switch flips. A RAW's
look is Apple's Auto, the look Auto already reproduces (ADR 0068); an unedited export writes what
is shown and an Original export copies the file (ADR 0038). This record decides how a RAW's look
is read and applied, where the two switches live, and how stored renderings follow the setting.
Video's look (neutral HLG's rendering stage) waits for the owner's exposure rule and is a later
increment that extends this record. Requirements: APP-108, APP-109, APP-110.

## Decision drivers

- One look per photo everywhere: a thumbnail, the loupe, the Edit pane, a hand-off and an export
  at any size draw the same filters.
- The sliders sit at zero on the look, and Auto keeps meaning Apple's Auto.
- A RAW render costs about what it did: RAW9 develops in about a second whatever the size.
- The catalog's stored renderings never show a look the setting no longer asks for, even when a
  render was in flight when it flipped.
- No caches or stored analysis before a measurement asks for them.

## Considered options

### Apple's filters applied under the sliders, read from the photo as shot (chosen)

- Good: it is Apple's Auto exactly, not a fit of it; the sliders stay at zero; the read is the one
  Auto makes (`AppleAuto.read`: the development at the stored preview's size, 2560 px, scaled to
  512 px). Read from the uncropped, as-shot development, the look is a property of the photo: a
  crop, an exposure move or an export's size does not change it.
- Bad: a render whose own development is not that one — an export at full size, a cropped photo,
  a photo whose exposure, white balance, Detail or Optics moved — develops the RAW once more for
  the reading (measured: about the cost of the render itself, RAW9 costs the same at 512 px as at
  2560 px).
- Failure modes: Apple's read fails to find a filter it would find on another size; the photo
  shows less look. The reading is logged (`op=render.defaultLook phase=read`).

### Auto's fit stored as slider values on import

- Bad: the sliders would not sit at zero, which the owner asked for, and a fit takes about a
  second per photo of enrichment's time.

### Apple's Auto read on each render's own development

- Bad: a thumbnail, a crop and an export would read slightly different filters (measured on 8
  RAWs: tone-curve points 0.01–0.02 apart, a black point 0.031 against 0.008), so the photo would
  look different in each.

### The setting in the preferences file, pushed to the catalog like RAW pairing

- Bad: the catalog holds renderings drawn under the setting. A render in flight when the setting
  flips would land after the release and keep the old look, and nothing in the catalog could tell.
  Kept in the catalog, the flip and the release are one write, and every rendering names the
  setting it was drawn under, which its write checks.

### The per-photo choice as a third value of a look picker

- Bad: nothing chooses among looks yet; a checkbox is what the owner asked for. A selectable look
  later replaces the Boolean with the look's name in the recipe, migrated.

## Decision

**The look.** `ImageRenderer.defaultLookReading` reads Apple's Auto (`AppleAuto.read`) from a
RAW's development as shot — no exposure, white balance, Detail or Optics of the recipe, uncropped,
upright, at the stored preview's size — held once in half-float memory (`heldInMemory`).
`ImageRenderer.applying` applies it (`look`) after the RAW's pipeline and before Brightness, so
every slider moves on top of it. A render whose own development is that one (an unedited or
slider-only thumbnail, the render enrichment makes of nearly every RAW) holds it in memory and reads
from it; any other develops the RAW once more. The live renderer reads it once per open photo.
A photo that is not a RAW, and every video, has no default look: its recipe and render key stay
exactly as they were (`DefaultLook.resolved`).

**Auto on top of it.** Auto's fit renders every candidate on top of the look and starts every
slider at zero, so on an uncropped RAW Auto lands near zero: the look already is Apple's Auto. The
target is Apple's Auto of the frame as recorded, never of the look.

**Settings.** Settings ▸ General ▸ `Show RAW photos with a default look`, on by default. The
catalog holds it (v87, table `default_look`, one row). `CatalogStore.setDefaultLook` writes it and,
in the same write, releases the rendering of every RAW Otos rendered whose recipe names no choice
of its own; enrichment draws each again, and its current images stay until then. v87 releases
every rendered RAW once, so existing libraries are drawn with the look. A rendering names the
setting it was drawn under — enrichment's result (`EnrichmentResult.defaultLook`) and the Edit
pane's products (`RenderedEditProducts.defaultLook`) — and the catalog refuses one drawn under a
setting that has since changed. Enrichment reads the recipe and the setting together
(`renderingEdit`); the window reads the setting at start and is its one editor; the loupe, the
edit pane, hand-offs and exports are handed it with the recipe.

**The per-photo choice.** `EditRecipe.defaultLook: Bool?`, nil to follow Settings. The Edit pane
shows a RAW's `Default Look` checkbox with the edit as a whole, as a video's Source line. Choosing
what Settings says clears the choice (the photo follows Settings again); choosing otherwise saves
it, one step, `Undo Default Look`. Like the source override (ADR 0071) it says how the recording
is drawn: Auto and Show Original keep it, Revert to Original removes it, and it counts as a pixel
edit, so a photo with only this choice is an edited photo.

**Export.** Unchanged in shape: JPEG and HEIC render the photo as shown, now with its look;
Original copies the file (ADR 0038). A hand-off of a RAW renders it as shown, its prepared file
keyed by the recipe with the look decided.

**Not decided here, and why.** An Immich account's row shows its server's thumbnail and preview
until Otos renders it (ADR 0046 §7), and a cloud-only RAW shows its provider's until its bytes are
local; neither carries a look before then, as neither carries an edit. A loupe already showing a
photo when the setting flips shows its new look once the photo is shown again after its rendering
lands.

## Consequences

- Every RAW render that draws the look pays about 20 ms for the reading, and one that cannot share
  its development pays a second development (`op=render.defaultLook developed=again`).
- Turning the setting off or on re-renders every RAW that follows it: enrichment's work, in the
  background, about a second a RAW. What is read from a RAW's thumbnail or preview (render
  signatures, search embeddings and text, descriptions) is owed again, as after any new
  rendering, and is read once more when the new rendering lands.
- v87 costs 266 ms and 17.9 MB of log on the reference library's shape; a RAW thumbnail with the
  look costs 8 % more (median 1051 against 976 ms on 31 reference RAWs), one that develops again
  for the reading about twice (`docs/research/2026-11-30-raw-default-look-cost.md`).
- `EditedMediaItem`, `PreviewImageLoader.Request`, `LiveEditRenderer` and `ImageRenderer.render`
  take the setting; a caller cannot forget it.
- The video increment adds neutral HLG and log to `DefaultLook`'s items, and its own stage.

## Confirmation

- `DefaultLookTests`: an unedited RAW drawn with Apple's Auto (APP-108); every render reads the
  same look (APP-108); a photo's choice over Settings both ways (APP-110); no look for a photo that
  is not a RAW (APP-108); Auto on top of the look stays near zero (APP-105, APP-108); turning the
  setting off releases exactly the renderings drawn under it (APP-109); a rendering drawn under the
  old setting refused from enrichment and from the Edit pane (APP-109); the checkbox's step and
  its return to Settings (APP-110); the choice in the recipe (APP-110).
- `CatalogStoreSchemaMigrationTests` (APP-109): v87 makes the setting on and releases rendered RAWs
  only. `CatalogMigrationFreezeTests` freezes it.

## Retirement proof

A look that every renderer computes from the photo in a few milliseconds without its own
development, shown equal across sizes on a reference set of RAWs, would retire the shared
development; a selectable look (issue #37) retires the Boolean choice.

## Reversal plan

A migration drops `default_look` and releases rendered RAWs again; `DefaultLook.isOn` returns
false; the checkbox and the Settings toggle go. A day's work.
