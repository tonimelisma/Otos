# 0014. Sidebar Selection And Source Lifecycle

- Status: accepted
- Date: 2026-07-08

## Context and problem

The sidebar lists fixed libraries plus connected removable/camera sources, with an
optional "All Media" aggregate. Two problems motivated this decision:

1. There was no default-selection policy. Startup always landed on "All Media" even
   with a single library or a connected card, and inserting a card never switched to
   it — wrong for a camera-import product where plugging in a card should take you to
   it.
2. Eject removed the source row but did not reliably eject the volume. The row was
   hidden by an internal *quiesce* (which flipped availability to unavailable, and
   the sidebar filtered on availability) *before* the physical unmount, and unmount
   failures were swallowed — so the row vanished while the disk stayed mounted.

### Decision Scope

This ADR owns which sidebar row is selected (startup default, on-attach, and after
the selected source disappears), whether the "All Media" aggregate row exists, and
the user-facing eject behavior for removable sources. It references but does not
own: catalog root persistence, availability, and attach/detach state (ADR 0013 and
the Store); grid rendering and grid selection (ADR 0006); catalog UI ownership
(ADR 0004). The rules live in the pure `SidebarSelectionPolicy`; the ViewModel
applies them and the Store owns the effects.

## Decision drivers

- Plugging in a card takes the user to it: Otos is a camera-import product.
- The sidebar mirrors what is actually mounted; UI and reality never diverge.
- Eject failure is a user-visible result, never a swallowed error.
- One selection owner and one application point, with no durable UI state beyond the
  remembered scope (ADR 0031).

## Considered options

The alternatives cover three separate questions.

Selection default:

### A pure priority policy computed from current sources (chosen)

- Good: a small pure function over the current source set; a card connected at launch is
  selected when nothing is remembered.
- Bad: on its own, it does not reopen where the user left off (ADR 0031 adds that on top).
- Failure modes: an empty pre-load publication could latch the default, so it is applied only
  after the first loaded state.

Chosen for the case where there is nothing to remember. The user asked to remember the last
selection too — reopen where they left off — and ADR 0031 adds it on top of this policy: a
remembered scope that still exists wins, and the policy decides everything else.

### Always All Media (the earlier status quo)

- Good: one fixed answer.
- Bad: ignores the common camera-import intent, and lands on All Media even with a single
  library.
- Failure modes: the user hunts for the card they just inserted.

### Remember the last selection across launches

- Good: reopens where the user left off; ADR 0031 adds it on top of the policy.
- Bad: alone, it has nothing to say when there is nothing to remember.
- Failure modes: a changed library set, handled by checking the remembered scope against the
  loaded roots instead of trusting it.

What counts as an attach:

### A new Store attachment generation (chosen)

- Good: a re-inserted card is selected again; an availability or activity change on a source
  already attached never re-selects it.
- Bad: needs a Store-owned, process-local `attachmentGeneration` on each source.
- Failure modes: a card mounted while the window is still loading lands at launch and loses to
  a remembered scope.

### A source becoming available

- Good: needs no new state.
- Bad: a card whose availability flaps without being re-mounted re-jumps the user for a
  transient event they did not cause.
- Failure modes: the selection jumps under the user.

### Never moving the user after launch

- Good: the user's place is never changed for them.
- Bad: inserting a card is the import intent, and a user on another row has to find the card
  themselves.
- Failure modes: an inserted card goes unnoticed.

Eject removal trigger:

### Drive removal from the real unmount event, with an "ejecting" state until then (chosen)

- Good: the row disappears only when the volume is gone; failure is a typed outcome and an
  alert.
- Bad: a row stays visible, spinning, for the length of the eject.
- Failure modes: a busy or failed eject leaves the source mounted and visible, with an alert.

This matches how the prior app (`Otos Studio`) drove removal from
`NSWorkspace.didUnmountNotification`.

### Hide on quiesce (the earlier status quo)

- Good: the row disappears at once.
- Bad: UI diverges from reality on failure: the row vanishes while the disk stays mounted.
- Failure modes: a still-mounted but hidden source, with its unmount failure swallowed.

## Decision

**Selection is governed by the pure `SidebarSelectionPolicy`, applied by
`CatalogWindowViewModel` whenever projected sources change:**

- `showsAllMedia(libraries:)` — the All Media row/selection exists **iff there are
  ≥2 fixed libraries**. All Media aggregates fixed libraries only (never
  removable/camera), so its visibility depends solely on the fixed-library count.
- `defaultSelection(libraries:removableSources:)` — priority: most-recently-attached
  connected removable/camera source → the single fixed library → All Media. Applied
  once at startup after the first *loaded* state (at least one library or removable
  root), before any explicit user choice (`userHasChosenSource`). An empty pre-load
  publication must not latch the default. A remembered scope that still exists
  (ADR 0031) replaces it at that same latch. With nothing remembered, a card
  connected at launch is what satisfies the camera-import intent.
- `selectionOnAttach(previous:next:)` — **attaching a card or camera takes the user
  to it**, wherever they are, matching Lightroom Classic, which answers a detected
  memory card by opening Import ("Show import dialog when a memory card is
  detected", General preferences —
  https://helpx.adobe.com/lightroom-classic/desktop/import-photos/file-import-formats-settings.html).
  A source counts as attached when its Store-owned,
  process-local `attachmentGeneration` is one the previous projected state did not
  carry. The generation advances only on a real attach, so a re-inserted card is
  selected again, while an availability or activity change on a source already
  attached never re-selects it. It applies only once a loaded state exists to diff
  against; the first loaded state is the launch, which `defaultSelection` owns. A
  card mounted while
  the window is still loading therefore lands at launch and loses to a remembered
  scope (ADR 0031), while one mounted a moment later is an attach and wins.
- `selectionOnSelectedSourceRemoved(...)` — if the selected source disappears, fall
  back to `defaultSelection` instead of leaving a dead selection.

The user's explicit sidebar click sets `userHasChosenSource`, which suppresses the
one-time default but not selection on attach. All of these route through the
single `setQueryDescriptor` writer, so automatic and manual selection share one path.

**Eject is honest and unmount-driven:**

- `quiesce` pauses the source's work — it cancels runtime work and awaits the
  cancelled scan, releases enrichment claims, and marks the source quiesced so no
  new enrichment is claimed there until it resumes — but **does not** flip
  availability, so the row stays visible. The sidebar
  shows a per-identity "ejecting" spinner while the eject is in flight.
- The eject releases Otos's own reads on the card first — it drains in-flight
  enrichment under the root (the work already running, however long it takes, since
  nothing new starts there), lets the preview loader finish its decodes there while
  refusing new ones, and releases a loupe player showing a card file — then unmounts
  the whole disk and ejects it through DiskArbitration (`DiskEjector`). One Eject resolves
  its disk once and is asked again after a busy refusal from the step it reached: a refused
  eject after a successful unmount retries only the eject, since the unmount took the
  volume's path away
  (`docs/research/2026-11-25-eject-retry-after-a-refused-eject.md`). An eject while
  an import is copying from the card is refused at once with the in-use alert. Success unmounts the volume, and the row
  disappears because the real unmount report (DiskArbitration removing the volume path) → detach removes it — UI and
  reality never diverge. Failure returns a typed `RemovableEjectOutcome`
  (`.ejected` / `.busy(displayName)` / `.failed(description)`), classified from the
  dissenter's status alone — `unix_err(EBUSY)` or `kDAReturnBusy` is busy
  (`docs/research/2026-10-23-diskarbitration-eject-status.md`); error text is never
  read. Busy/failed surface an alert, the spinner clears, and the source stays mounted
  and visible.

### Why This Is Simplest Correct

The selection rules are a small pure function over the current source set — no
durable UI state, no second selection owner, one application point. Driving eject
removal from the OS unmount event (rather than an internal availability flip) makes
the sidebar a faithful mirror of what is actually mounted, and a typed outcome makes
failure a first-class, user-visible result instead of a swallowed error.

## Consequences

- The sidebar never shows a stale selection or a still-mounted-but-hidden source.
- "All Media" quietly disappears when a single library is the whole world.
- Busy-eject detection depends on the OS error shape; the outcome mapping is a small
  heuristic that logs the underlying error for refinement.

### References

- Implemented in `OtosKit/Services/SidebarSelectionPolicy.swift`,
  `OtosKit/ViewModels/CatalogWindowViewModel.swift`,
  `OtosKit/ViewModels/CatalogWindowViewModelMutation.swift`,
  `OtosKit/Services/CatalogWindowPolicy.swift`, `OtosKit/Views/SidebarView.swift`.
- Tested by `OtosTests/SidebarSelectionPolicyTests.swift`,
  `OtosTests/CatalogWindowViewModelDefaultSelectionTests.swift`,
  `OtosTests/RemovableEjectOutcomeTests.swift`.
- Requirements ARC (ViewModel ownership) and the APP sidebar rows.
- ADR 0013 (removable and device sources); prior-app reference:
  `../Otos Studio_old` `DiskVolumeCommandService` + `MediaRootPresenceEventSource`.

## Confirmation

- `OtosTests/SidebarSelectionPolicyTests.swift`,
  `OtosTests/CatalogWindowViewModelDefaultSelectionTests.swift` and
  `OtosTests/RemovableEjectOutcomeTests.swift` (tagged APP-002, APP-008, APP-029, APP-057 and
  ARC-005) pin the selection rules and the eject outcome classification.
- Review rule: every automatic and manual selection goes through `setQueryDescriptor`; the
  sidebar never filters a source out on quiesce.

## Retirement proof

A product change in which attaching a card no longer means import intent, or a source model in
which the OS reports unmount through something other than DiskArbitration, shown in a
superseding ADR with the new selection and removal rules and their tests.

## Reversal plan

The selection rules live in `SidebarSelectionPolicy` alone, so changing a default or the
on-attach jump is a change to that pure function and its tests. Hiding the row on quiesce again
would mean flipping availability in `quiesce` and dropping the "ejecting" state from
`SidebarView`; it restores the stale-row failure and needs a product decision. No schema
changes.
