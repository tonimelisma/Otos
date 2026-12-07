# The first search on a new library pays for the tower's runtime form (2026-12-06)

## Question

The weekly run of 2026-12-06 missed `search.firstResultsMs` (1,491 ms against 1,000), and five reproduction tours on the reference library (160,002 generated items) missed it again: 1,813, 1,383, 1,386, 1,674 and 1,428 ms. The November weekly runs passed at 334–381 ms. What does the first search wait on, and why did it pass before?

## Evidence

One tour (9b4706e5), read from its own unified log:

| time | line |
| --- | --- |
| 22:25:01.493 | `search.encoder phase=prepared loadMs=1037 warmUpMs=45` (at the first grid) |
| 22:26:45.773 | `tour phase=library`: the generated library's first walk ended; step 1 starts |
| 22:26:58.404 | the search's intent; the query is typed at once (`submit=immediate`) |
| 22:26:58.631 | `search.words phase=shown ms=116`, `search.match labels=0 textMatches=0 matched=0` |
| 22:26:59.721 | `search.tower phase=warmed cause=focus ms=1317 diskReadMB=343 pageIns=21430 cpuMs=5020` |
| 22:26:59.748 | `search.tower phase=predicted ms=22 diskReadMB=0` (the query's own prediction) |
| 22:26:59.832 | `tour phase=step kind=search label=searchMany firstMs=1428 firstItems=11` |

- **The words answer had nothing to match.** On a brand-new library no scene label and no text is read yet when the tour searches (`labels=0`, `textMatches=0`), so the first results wait on the picture tower.
- **The tower's pages were gone.** It was prepared 117 s before the query, at the first grid. While the library's walk and enrichment ran, macOS dropped its mapped pages. The focus warm-up read them back: 343 MB in 1,317 ms, with 5 s of CPU.
- **The pages were in place again a moment later.** The query's own prediction took 22 ms.

## Why November passed

The November tours toured before the library's walk ended. Their first step came 1.2–1.5 s after launch, and their search 8–19 s after it, while the tower was still resident and its scene labels were already read: `firstItems=41`–`66` came from the words answer. Today's tour starts with the library's first walk done (`tour phase=library`, about 105 s in), so its search comes about two minutes after the tower was loaded, through the whole of the walk's enrichment. This is the case ADR 0048 already names: "A query submitted in the same instant as the focus, as the tour types it, still pays the page-in inside its first search."

## What the tower costs in memory

A probe (a command-line tool, not committed) loaded the shipped `SigLIP2Text.mlpackage` (int8 weights, 87 MB) under three configurations on this 16 GB Mac. It predicted three times, then listed the process's mapped files (`vmmap`):

| configuration | load | prediction |
| --- | --- | --- |
| `.cpuOnly` | 1.19 s | 50 ms |
| `.cpuOnly`, `specializationStrategy = .fastPrediction` | 9 ms (compiled earlier) | 40 ms |
| `.cpuAndNeuralEngine` | 0.72 s | 37 ms |

Each one maps the same compiled program, `com.apple.e5rt.e5bundlecache/…/main_bnns/bnns_program.bnnsir`, at 343 MB (`vmmap`'s 327M). Core ML's CPU path expands the 87 MB of int8 weights into a program almost four times larger. Its pages are clean and file-backed, so macOS evicts them under pressure, and nothing in the process keeps them (wiring them was rejected in ADR 0048).

## Conclusion

- **The miss is the tower's runtime size.** The first search waits for 343 MB to be read back whenever macOS has dropped the tower and the words answer has nothing yet. On a 16 GB Mac doing a new library's enrichment, that is every time.
- **The fix is a smaller runtime form of the same tower** (below): the same 8-bit weights, computed in Float16.
- **Nothing in Otos's own scheduling closes it.** Preparing the tower later or warming it again on a cadence would put time in place of a fact (ADR 0033), and keeping its pages wired was rejected.
- Not settled here: why one reading of the text reader's first session ended its session (`e5rtError … 13`) in this tour, a new process on a fresh sandbox home. Its next session read normally.

## The fix: the same tower, computed in Float16

The shipped package was converted again with coremltools 9.0, offline, from its own program: the same 8-bit weights, with `compute_precision=FLOAT16` (and macOS 15 as the minimum target, as before). A second variant, the weights decompressed to Float16, was also converted and lost: its package doubled to 172 MB and its program mapped the same 171.5 MB.

| tower | package | program mapped | prediction (warm) |
| --- | --- | --- | --- |
| shipped: 8-bit weights, Float32 compute | 86.4 MB | 342.9 MB | 12.5 ms |
| 8-bit weights, Float16 compute | 86.0 MB | 171.5 MB | 7.2 ms |

The program sizes are what the test process maps for the tower (`SearchModelTests/theTextTowersProgramIsMappedAtSixteenBits`). Its bound, 256 MB, sits between the two precisions: on CI's runner the Float16 program maps 180.4 MB, not 171.5, so a bound fitted to one Mac failed there.

Its embeddings against the shipped tower's, through the shipped tokenizer and token table:

- over the 2,682 strings of `tokenizer-reference.tsv` (17 languages): cosine minimum 0.998062, 1st percentile 0.999696, mean 0.999936;
- against the full-precision reference embeddings (`text-embeddings.json`): `golden gate bridge` 0.99951 shipped, 0.99943 Float16; `koira` 0.99955 and 0.99951. All four reference strings stay above `SearchModelTests/theTextPathReproducesFullPrecision`'s 0.99;
- each string's ten nearest neighbours among the 2,682: 97.7% the same on average, and the nearest the same for 94.5%.

The image tower is unchanged, so no stored embedding goes stale (`SearchEmbedding.revision` stays 3).

One tour of this change on the reference library (`script/scorecard.sh --tour --dev --optimized --seed 160000 --seed-media small`, scorecard `20261207T075159Z`): the first search's results came in 336 ms (`search.firstResultsMs`, target 1,000), against 1,383–1,813 ms on the five tours before it. In this tour macOS kept the program: the focus warm-up read 0 MB in 14 ms (`op=search.tower phase=warmed diskReadMB=0`), where the tour above read back 343 MB in 1,317 ms. One tour does not say how often macOS drops the smaller program; when it does, half as much is read back. The weekly run measures it again.

## Sources

- The tours' scorecards, `build/scorecards/20261207T*-tour.json`, and the weekly run's `20261207T041802Z-weekly.json`. The November weekly runs: `20261119T030029Z`, `20261119T031812Z`, `20261126T204649Z`.
- The tours' unified log, pid of each tour (`script/logs.sh show`).
- ADR 0048, "The intent to search warms a prepared tower".
