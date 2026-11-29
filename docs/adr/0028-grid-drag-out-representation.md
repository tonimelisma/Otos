# 0028. Grid Drag-Out Representation

- Status: accepted; the representation is superseded in part by
  [ADR 0037](0037-hand-off-of-edited-photos.md)
- Date: 2026-09-13

## Context and problem

ADR 0012 decided what ⌘C places on the pasteboard for selected assets — one original
file URL per asset, references only — and named drag-and-drop out of the grid as an
adjacent decision requiring its own ADR. APP-038 is that drag. The same facts
apply: Otos is unsandboxed, so a plain file URL is directly readable by the receiver;
a file URL is the only representation that works for video and the only one that
attaches at full fidelity for a few bytes; and byte reads must never accidentally
materialize a dataless cloud placeholder.

Two mechanics are specific to the grid. `MediaGridCollectionView` owns `mouseDown`
and never calls `super` (APP-011: AppKit's native mouse selection races the
ViewModel-owned model), so AppKit's own drag initiation never runs and the view must
detect the drag itself. And the grid applied a plain click on an already-selected tile
at mouse-down, which would collapse a multi-selection before a drag could carry it.

### MECE Decision Scope

Owned here: the drag pasteboard representation for assets dragged out of the grid or
filmstrip, the rule for which assets a drag carries, the drag source's operation mask,
and the mouse-down deferral that makes a multi-item drag possible.

Referenced, not owned: the selection model and click semantics (APP-010/011); the
clipboard representation (ADR 0012); asset→URL construction (`MediaAssetID.fileURL`).

Adjacent decisions requiring their own ADR when built: dropping files *onto* Otos; a
file-promise drag that renders or transcodes at drop time; any pixel representation.

## Decision drivers

- The drag carries what ⌘C carries (ADR 0012): references only, full fidelity, video
  included.
- Otos reads no bytes and materializes no dataless placeholder for a drag.
- Mouse selection stays owned by the ViewModel (APP-011), so the view detects the drag itself.
- A multi-selection survives the mouse-down that starts its drag, as in Finder.

## Considered options

### File URLs only (chosen)

- Good: tiny, lossless, works for video and every file receiver, reads no bytes.
- Bad: does not drop as inline pixels into a browser text field — the same accepted gap as
  ADR 0012.
- Failure modes: a receiver that reads a dataless original downloads it as its own act.

### `NSFilePromiseProvider`

- Good: designed for content that exists only at drop time.
- Bad: every dragged original already exists on disk, so a promise would add a callback, a
  temporary file and a second code path to produce a copy Finder would have made itself.
- Failure modes: none the ADR records beyond the extra path.

Rejected until a transcoding export exists.

### Restoring `super.mouseDown` for drag initiation

- Good: AppKit's own drag initiation, with no detection in the view.
- Bad: would hand mouse selection back to AppKit's undocumented commit timing.
- Failure modes: that timing races the model APP-011 requires. Rejected.

## Decision

The drag carries one writer per asset as ADR 0037 chooses it: a pasteboard item carrying
only the `public.file-url` of a file that is ready (an unedited still or untrimmed video's
original, a cloud placeholder included, or a file prepared earlier in the launch; the item
ADR 0012's Copy writes), or a file promise that prepares the photo's file when the receiver
asks. The selection and timing rules below stand.

A drag out of the grid or filmstrip writes one original **file URL** (`public.fileURL`)
per asset, in display order, and nothing else — the objects ⌘C writes. A drag that
starts on a selected tile carries the whole selection; one that starts on an
unselected tile carries that tile alone (Finder's rule). The source offers `.copy`
outside Otos and nothing within it, since Otos has no drop target. Otos reads no bytes
and requests no materialization; a receiver that reads a dataless original downloads
it as its own act on a file the user handed it.

A plain mouse-down on an already-selected tile does not change the selection at
mouse-down; the change waits for mouse-up, and a drag that begins in between cancels
it. Every other click applies at mouse-down, and a double-click applies then
opens. The decision is a pure function (`MediaGridDragPolicy.decision`) so the timing
rule is tested, not inferred.

## Consequences

- Dragging photos and videos into Finder, Mail and Messages works at full fidelity
  with no byte I/O in Otos.
- A plain click on a selected tile commits on mouse-up rather than mouse-down; the
  visible difference is a few milliseconds and it is what Finder does.
- The drag image is a snapshot of each visible tile; assets scrolled out of view share
  the origin tile's frame.

### Living Documentation Impact

- `docs/requirements.md`: APP-038.
- ADR 0012: drag-out moves from "adjacent" to "decided here".
- `docs/architecture.md`: where-to-change row for drag-out.

## Confirmation

APP-038 is validated by `OtosTests/MediaGridDragTests.swift` (including the pure
`MediaGridDragPolicy` timing rule) and `OtosTests/HandOffTests.swift`; APP-011 by
`OtosTests/GridSelectionTests.swift`, `OtosTests/CatalogWindowViewModelSelectionTests.swift`
and `OtosTests/CatalogWindowViewModelViewModeTests.swift`.

## Retirement proof

Retired in full when every drag goes through ADR 0037's hand-off writers and the selection
and timing rules move there, or when Otos gains a drop target that needs a different operation
mask.

## Reversal plan

The representation is already ADR 0037's to change. Undoing the mouse-up deferral removes it
from `MediaGridDragPolicy.decision` and its tests, and a multi-item drag then collapses to the
clicked tile; APP-038 changes with it.
