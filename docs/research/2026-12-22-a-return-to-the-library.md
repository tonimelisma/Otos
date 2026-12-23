# A return to the library on the reference library (2026-12-22)

## Question

Single tours of the reference library (`script/scorecard.sh --tour --dev --optimized --seed
160000 --seed-media small`) missed `click.returnMs` (0.3 s) on every run but one: 402 ms on
2026-12-07, 558 ms on 2026-12-19, while the weekly run of 2026-12-16 passed at 281 ms (issue
#117). What does the tour's return to the library wait for?

## Method

- Two tours of `ec215bad` on an 8-core, 16 GB Mac, the window on screen and the installed app
  quit. The machine was not quiet: two unrelated processes held a core each, and the
  system's memory pressure was at `warning` before Otos launched (so `machine.pressureCaused`
  printed NOT-JUDGED).
- The second tour's whole unified log was kept with its own `log stream` beside the
  scorecard's capture: the scorecard deletes its capture, and `log show` read back after
  the tour had lost every line after the library's walk ended (the store rotated them).

## Evidence

| tour | return library | its order read | of which SQL / map | grid |
| --- | --- | --- | --- | --- |
| 1 | 333 ms FAIL | 253 ms | 162 / 91 ms | 189 ms |
| 2 | 596 ms FAIL | 523 ms | 434 / 88 ms, 50 MB read from disk | 194 ms |

- **The return read all 160,002 rows again.** In tour 2 the library's held order had been
  patched by key until the tour left it (`op=catalog.store.query.order phase=keyed`). The
  tour then opened People, Places, On This Day and Duplicates, which read 78, 109 and 8 rows,
  and returned 1.5 s later, 37 Store changes on, all of them capture dates a keyed read
  patches. Yet the return logged `op=catalog.store.query.order phase=finish count=160002`,
  a full read.
- **Why.** The projection holds an order per slot (`CatalogProjectionReads.Slot`): All Media
  had its own, and every other scope shared one, the last read. The tour's library is
  `.library(path)`, not All Media: with one fixed library the sidebar has no All Media row
  (`SidebarSelectionPolicy.showsAllMedia`), and its library is the scope the window opens on
  (`defaultSelection`) and every return lands on. Places, On This Day and Duplicates each
  replaced its held order in the shared slot, so nothing was held for the return.
- **Why the number varies.** The full read is a scan of the date index with its rows mapped
  to the window's IDs: 160–250 ms with its pages resident, 434 ms of SQL when the machine's
  memory pressure had evicted them. The weekly run's 281 ms passed by that margin.

## Decision

The slot All Media had is the home scope's: the scope a return to the library lands on, All
Media or the one library when there is one (`SidebarSelectionPolicy.wholeLibraryScope`, which
the launch's default selection also uses). The projection still holds at most two orders
(ADR 0005, "A scope the user returns to paints from what it last showed").
`ProjectionEnrichmentCoalescingTests/aReturnToTheOneLibraryReadsNothing` holds it.

Rejected: holding every library's order beside All Media's. It would also serve a return to
one library of several, but holds a second copy of every order, past the bound the weekly
`WindowMemoryTests` sets on the projection's held IDs.

## Sources

- Tour scorecards `20261223T040816Z-ec215bad-tour.json` and the second tour's kept log (not
  committed: they hold the build machine's paths).
