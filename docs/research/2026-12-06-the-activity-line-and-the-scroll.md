# The Activity line and the continuous scroll (2026-12-06)

## Question

The weekly run of 2026-12-06 was the first whose continuous scroll was measured: before it, every run's window was occluded. On the reference library (160,002 generated items), five tours measured `scroll.hitchMsPerSecond` at 58–216 against Apple's 5. The highest readings came after the Activity board's counts were paced (PR #83). What holds the main thread while the grid scrolls?

## Method

- **A profile of the tour's scroll.** `xctrace record --template "Time Profiler" --attach <pid>` attached to the tour's optimized dev build from its launch, on one tour of `script/scorecard.sh --tour --dev --optimized --seed 160000 --seed-media small`. The main thread's samples were read for the 8 s between `op=ui.scrollHitches phase=start` and `phase=finish`. Each sample was classed by the first of these on its stack: the probe's own scrolling, a constraint pass, a SwiftUI graph update, the window's layout, a Core Animation commit, a main-actor task.
- **The log of the same 8 s.** The tour's unified log, counted by `op=` and thread.
- **A probe build, not shipped.** In this build the window took the board's first snapshot and dropped the rest. It was toured the same way.

## Evidence

The profiled scroll reported 189.9 ms/s. Its main thread ran 5,169 of the 8,000 ms. By class:

| class | ms |
| --- | --- |
| SwiftUI graph updates | 1,717 |
| Core Animation commits | 1,330 |
| the probe's scrolling (`NSClipView scrollToPoint:`) | 716 |
| the window's layout (tiles laid out and made) | 474 |
| constraint passes | 366 |
| main-actor tasks (the grid's detail merges, reconfigures) | 294 |
| other | 270 |

- **Almost none of the SwiftUI time is in Otos's view bodies.** `OtosApp.body` holds 58 ms and `ActivityLine.body` 9 ms. The rest is the graph propagating invalidations and laying out the hosting views.
- **The log names what invalidated it.** In the same 8 s, the main thread applied 180 window states (`op=ui.state.apply`), and the board published 415 times (`op=activity phase=changed`), about 50 a second. The board's lines alternate a short pass in and out of its working set: `findingDuplicates`, which rebuilds the duplicate groups in a few milliseconds after each enrichment batch. ADR 0058 shows such a pass for as long as it runs, so each publication is the fact.
- **Each publication re-rendered the sidebar.** `SidebarColumn`'s body read `activityPresentation` inside its `safeAreaInset`, so every board publication invalidated the sidebar's rows with the line. `activityPresentation` also reads People's unchecked tally, which changes with every face analysed (`op=people.state phase=applied`, 104 in the scroll).
- **Why PR #83 raised the number.** Before #83, the board's slow counts held its loop back: main's first tour logged 3 publications in its scroll, at 62 ms/s. With the counts off (the probe of #83) it logged 412, at 123 ms/s. With #83's pacing it logged 415, at 172–216 ms/s.
- **The probe.** With the board's later publications dropped, the scroll measured 110.1 ms/s.

## Decision

The sidebar hosts the line as its own view, `SidebarActivityLine`, which reads `activityPresentation` in its own body. A board publication, People's tally or an account's sync re-renders the line alone. `WindowRenderDependencyTests/aBoardPublicationRendersTheActivityLineAlone` holds it (ARC-068).

The board's publications stay as they are: ADR 0058 shows a short pass for as long as it runs and sets no minimum time on screen, and what they cost is now one line's update.

## After

Not measured yet. The tour of this change ran after the Mac's display had turned off and its screen had locked, and the scroll step refused the occluded window (`reason=windowOccluded`), as it must. The probe bounds what this change can win: with every later publication dropped, 110.1 ms/s, against 172–216 ms/s. The change keeps the publications and costs each one the line's update alone, so its reading should land near that bound. The next weekly run measures it, and `WindowRenderDependencyTests` is its deterministic twin.

## What is left

The scroll still misses 5 ms/s. The costs that remain on the main thread, from the profile above:

- the Core Animation commits;
- the probe's own scrolling, in AppKit's moving of the clip view's subviews;
- the window's layout of new tiles;
- a window-wide constraint pass in every display cycle;
- the window-state applies, 21 a second while a new library is enriched.

Each is measured and fixed or filed on its own.

## Sources

- The trace and logs of the tours of 2026-12-06 (not committed: they hold the build machine's paths).
- `script/scorecard.sh` scorecards `20261207T051555Z`, `20261207T053334Z`, `20261207T062808Z`, and the probe's `20261207T070627Z`.
