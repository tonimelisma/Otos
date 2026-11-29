# 0016. View Modes And Preview Decode

- Status: accepted
- Date: 2026-07-10

## Context and problem

Otos has loupe and compare browser modes (APP-020, APP-021). Loupe needs a full-size (display
long-edge) decode of the focused original. The catalog already has a 256 px
thumbnail overlay produced by `EnrichmentCoordinator` / `MediaEnricher`
(ADR 0009), but nothing decodes originals for on-screen preview. Byte reads must
gate on `FileMaterialization.status` (ADR 0008); accidental faulting of dataless
cloud placeholders is forbidden.

### MECE Decision Scope

This ADR owns:

- Who may read original bytes for on-screen preview (loupe/compare).
- Where full-size / display-edge decode lives.
- The preview outcome model (image / downloading / unavailable).
- Rejected alternatives for preview production and storage.

This ADR references, but does not own:

- Overlay lifecycle and materialization permission (ADR 0008).
- Thumbnail enrichment storage and staleness (ADR 0009).
- Grid rendering, filmstrip parameterization, and selection model (ADR 0006;
  selection ownership on the ViewModel).
- Compare pair semantics (APP-021; no separate ADR
  until persistence or a second owner appears).
- Compare's active pane is a transient positional keyboard-command target only;
  it is not a Select/Candidate role and never owns a curation value.

## Decision drivers

- Byte reads gate on `FileMaterialization.status` (ADR 0008); accidental faulting of dataless
  cloud placeholders is forbidden.
- No media I/O or decode on the MainActor.
- User-initiated viewing has its own lifetime and cancellation, apart from background
  whole-library enrichment.
- The loupe never goes blank and never regresses to a placeholder (APP-015).
- Memory held is sized by what a pane can come back to.

## Considered options

### A dedicated `PreviewImageLoader` actor as the only full-size decode path (chosen)

- Good: one dataless gate, one coalescing point and one cache policy for loupe and Compare,
  sharing the `MaterializationCoordinator` and the `ImageRenderer` with enrichment.
- Bad: viewing a dataless original accepts its download cost.
- Failure modes: same-session file-content staleness (original bytes change while a cache
  entry remains) is an accepted limitation.

### Enrichment-side pregenerated large previews on disk

- Good: opening a photo reads a stored file, with no download first.
- Bad: rejected here before measurement; reversed by ADR 0035 once 92% of the library's RAWs
  measured cloud-only, so opening a photo meant a download first. The loader now decodes the
  stored preview for every request short of full resolution.
- Failure modes: disk spent on previews (owned by ADR 0035).

### SwiftUI `AsyncImage` / direct `NSImage(contentsOf:)`

- Good: no code of Otos's own.
- Bad: no dataless gate, no coalescing.
- Failure modes: main-thread decode risk, and accidental materialization.

### Extend `EnrichmentCoordinator` to also serve loupe

- Good: one image pipeline.
- Bad: mixes background whole-library enrichment with user-initiated viewing.
- Failure modes: different lifetime and cancellation in one owner.

### Decode on MainActor inside the loupe view

- Good: the simplest code.
- Bad: violates the MainActor media-I/O rule.
- Failure modes: a hang for every decode.

## Decision

Loupe also has `VideoPreviewLoader` (`@MainActor` stateless
factory) for click-to-play inline `AVPlayerView` (`controlsStyle=.inline`) with
the same `ensureLocal` demand and re-check before the byte-backed player item
as preview decode; compare stays poster-only.

**`PreviewImageLoader` is a dedicated actor and the app's only full-size image
decode path.** Loupe and compare call it with a target long edge (main-display backing
scale × window long edge). It:

1. Asks the shared `MaterializationCoordinator` for the original
   (`ensureLocal`, interactive priority). The coordinator owns where an original's
   bytes are (`locality(of:)`: `local`, `fetchable`, `unreachable`): for an in-place
   root, its `SF_DATALESS` status; for a root that stages its originals (a camera), a
   file absent from the staging folder is fetchable, not missing (ADR 0046 §4).
   Every other byte reader that may fetch — video playback, the edit lanes, export,
   hand-off — asks the same two questions.
2. When the original is fetchable, the coordinator transfers it and the loader awaits
   it. Interactive materialization is
   *persistent*: it re-asserts the provider request every 500 ms and waits until the
   bytes arrive, which the file's vnode reports, or the request is cancelled, with no fail-fast and no deadline
   (APP-023). There is therefore no "attempt did not materialize" outcome to report —
   the loader returns the decoded image, or `.unavailable` when the file is genuinely
   absent or the request was cancelled. It then checks `FileMaterialization.status`
   again immediately before the byte read.
3. Decodes a still with no stored preview from its original through the interactive
   `ImageRenderer` (ADR 0035), at the stored preview's size short of full resolution, so a
   photo at fit is the same whether its preview is stored yet or not; the renderer shares
   its budget and any render of the same photo already asked for with enrichment. A
   rendering its decode did not already draw as a `DisplayImage` (a JPEG's scaled decode, a
   HEIC's, a developed RAW, an edited still) is drawn into one once (`DisplayImage.shown`),
   so Core Animation keeps no second copy (`docs/research/2026-11-17-full-size-view-on-originals.md`).
4. Decodes video posters via `QLThumbnailGenerator` at the same target; loupe
   video playback after 0069 is via `VideoPreviewLoader` → `AVPlayerView` (not here).
5. Coalesces per-id in-flight work and holds only what a pane can come back to: the
   screen-sized decodes of the last three photos asked for (both Compare panes and the
   photo just left), by count, never a full-resolution decode, which only the pane showing
   it holds. A pane holds the image it shows, so a larger cache held only photos nobody
   was looking at: ten photos walked held about 160 MB of stored previews in the old
   256 MB LRU, three held with the one shown add 63 MB (`docs/research/2026-11-16-image-memory-while-used.md` §3).
   Rejected: a byte budget, which sizes the cache by the photos' pixels rather than by the
   one return it exists for, and holding a full-resolution decode for a return, a few
   hundred megabytes for a photo the loupe reopens at fit (APP-040). Leaving the full-size
   view lets go of all of them (`releaseHeldPhotos`, synchronous from `exitToGrid`): no pane
   is left to return. A decode whose every waiter is cancelled is cancelled with them, stops
   before it reads a byte, and is never held.
6. Makes every image a layer shows — the loupe's and Compare's photos, a live edit, the
   grid's thumbnails, the face tiles, On This Day's covers, Places' and Duplicates' tiles —
   a `DisplayImage` (`OtosKit/Support/DisplayImage.swift`), the one type a layer or SwiftUI's
   `Image` is handed. Its only constructor draws the pixels, off the main actor, into an
   IOSurface of its own (8-bit premultiplied BGRA), made an image by
   `VTCreateCGImageFromCVPixelBuffer`: Core Animation shows it with no copy, and the
   window's commit that first shows it does no work for it. A stored file (a preview for a
   screen-sized request, a thumbnail) is decoded by Image I/O at no more than the pixels it
   is shown at — whole when the file is no larger, else scaled by
   `CGImageSourceCreateThumbnailAtIndex` — and drawn; a live edit is rendered by Core Image
   straight into the surface; a cut Otos draws itself (a face tile) is drawn into it. A stored
   thumbnail is never larger than a grid tile shows it, so it is decoded whole.
   Rejected:
   - Handing a layer Image I/O's whole decode of a JPEG as it returns it. It is an IOSurface
     in the codec's YCbCr layout (about 1.6 bytes a pixel, where the drawn form is 4), but
     the decoder fills it only when Core Animation first shows it, in the window's commit on
     the main thread: 3–3.5 ms for each 256 px thumbnail, so every new row of a scroll
     dropped frames, at any library size
     (`docs/research/2026-11-18-display-images-drawn-before-shown.md`). The smaller form is
     not worth a decode on the main thread.
   - Converting the drawn pixels to a YCbCr surface off the main actor to keep the smaller
     form: it shows as cheaply, but the decode still goes through BGRA, so it adds a second
     conversion (2–3 ms a thumbnail) to save memory no measurement asked for.
   - Drawing a decode into a bitmap context or into mapped memory of Otos's own: Core
     Animation copies either for display and keeps the copy with the image, two full copies
     an image.
   - SwiftUI's `Image` for Compare, whose display list keeps the last image it drew after
     the pane is gone (`docs/research/2026-11-16-full-size-view-memory.md`,
     `docs/research/2026-11-16-tile-images-shown-once.md`).

The 256 px enrichment thumbnail paints immediately in loupe; the full decode
replaces it when ready (APP-015 monotonic rule — never blank, never regress to
placeholder).

## Consequences

- `PreviewImageLoader` remains the sole full-size decode owner, while
  `MaterializationCoordinator` is the sole provider-transfer scheduling owner shared
  with enrichment. Both consumers recheck live `FileMaterialization` status before
  reading bytes.
- Interactive preview demand prevents new device/background transfer dispatch until
  no effective interactive waiter remains. Same-ID lower-priority work is promoted
  while queued or joined in flight without a duplicate provider request; an
  interactive join raises the in-flight entry's effective priority immediately,
  and cancellation lowers it only when that last interactive waiter leaves.
- Viewing a dataless original accepts its download cost (consistent with
  ADR 0008's permission for deliberate materialization).
- Pane content is identity-keyed: `PanePreview` binds a decode to its
  `MediaAssetID`, and the ViewModel's sole staleness guard is
  `expectedAsset(for: slot) == id`. Generation counters are not used. A slot
  whose expected id already matches keeps its preview across pair/focus churn;
  a mismatched or nil expectation clears that slot and re-requests. Each
  `PaneSlot` owns at most one `paneRequestTasks` entry at `.userInitiated`; superseded
  requests cancel after the detail fetch before enqueueing another decode. There is no
  downloading-retry task: the pane's 500 ms re-request was correct when an attempt lasted
  120 s, and became a hot loop when the fail-fast shortened attempts ~24×. The spinner is
  driven by an outstanding request, and a cancelled request deliberately does not clear it
  — its replacement already owns that slot. `PreviewImageLoader`'s per-id dedup task is
  also `.userInitiated` so decode does not inherit ambient/default QoS.
- Entering Compare activates the right position; clicking a pane activates only
  that position; strip replacement and sliding activate the arriving position;
  swapping exchanges the two asset identities while preserving the active
  position. `MediaChoice` remains attached to each asset across the swap.
- The filmstrip uses a horizontal `NSCollectionViewCompositionalLayout`
  configuration (not the grid's `MediaGridLayout`) so the outer clip
  view scrolls horizontally. Orthogonal section scrolling was rejected: an
  embedded orthogonal scroller never posts the controller's clip-view bounds
  changes, which starves scroll-driven detail queries and preheat. The strip is one
  section, which the compositional layout solves once, and needs no insert/remove
  choreography.
- Same-session file-content staleness (original bytes change while a cache entry
  remains) is an accepted limitation; no stamp plumbing.
- Requirements APP-020 / APP-021 / APP-022 / APP-023 record loupe/compare entry,
  strip scroll loading, and preview decode policy.
- Instrumentation: `MediaIO` signposts + `op=preview.decode` notice logs with
  `decodeMs`, `source` (storedPreview / render-<decoder> / quicklook), and materialization
  outcome.

## Confirmation

- APP-020, APP-021, APP-022, APP-023 and APP-040 tests: `PreviewImageLoaderTests`,
  `PreviewImageLoaderSizeTests`, `MaterializationCoordinatorTests`, `FileMaterializationTests`,
  `ImageMemoryTests`, `PanePresentationTests`, `VideoPreviewLoaderTests`,
  `LoupeVideoPreparationTests`, `ComparePairPolicyTests`, `CatalogWindowViewModelViewModeTests`,
  `CatalogWindowViewModelLoupeZoomTests` and `MediaGridStripInputTests`; `DisplayImageTests`
  for the drawn surface; APP-015's `MediaGridPaintInvariantTests` for never-blank.
- Review rule: a full-size decode outside `PreviewImageLoader`, or a byte read without the
  `FileMaterialization.status` re-check, contradicts this ADR.

## Retirement proof

A platform or provider in which reading a dataless original can no longer fault it by
accident, or a product change that drops loupe and Compare, shown in a superseding ADR; or a
measurement that a second decode owner removes a cost the user feels.

## Reversal plan

Folding preview decode into another owner means moving `PreviewImageLoader`'s gate,
coalescing and cache into it, re-pointing loupe and Compare, and keeping APP-023's tests
green against the new owner. No schema change; `DisplayImage` stays as the one type a layer
is handed.
