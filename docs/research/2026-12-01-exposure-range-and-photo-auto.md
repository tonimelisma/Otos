# Photo Auto after the camera chain, and Exposure to ±5 (2026-12-01)

Two measurements for ADR 0077 (issues #54 and #71): photo Auto's fit against Apple's look after
ADR 0076 changed the slider chain for every picture, and camera video Auto once Exposure runs
−5…+5. Measured on the M1 Pro (8 cores, 16 GB), macOS 27, in the test build, through temporary
test-host harnesses that are not committed; the numbers are their output.

## Photo Auto on three trees

**Method.** The 31 reference RAWs of `2026-11-29-auto.md`, numbered as there, each read through
the Edit pane's own path (`LiveEditRenderer.autoAdjustment` on the opened RAW, no edit). ΔE is the
fit's own: mean CIELAB at 128 px against Apple's Auto. Three trees: before ADR 0072's local
contrast stage (#53), before ADR 0076's chain (#70), and main after #70, one run each.

| | before #53 | before #70 | main |
|---|---|---|---|
| Median ΔE | 0.878 | 0.997 | 0.954 |
| Mean ΔE | 1.124 | 1.353 | 1.271 |
| Median renders | 74 | 75 | 71 |

Against the tree before #70, main is better on 22 photos and worse on 8 (by more than 0.005);
against the tree before #53 it is better on 12 and worse on 18. ADR 0076's chain recovered about
a third of the loss #54 reports, so photo Auto did not regress with it.

| # | scene | before #53 | before #70 | main | main − before #70 |
|---|---|---|---|---|---|
| 1 | underexposed | 0.35 | 0.35 | 0.34 | −0.02 |
| 2 | underexposed | 0.35 | 0.36 | 0.29 | −0.06 |
| 3 | night | 0.88 | 1.30 | 1.20 | −0.10 |
| 4 | night | 2.14 | 2.31 | 2.12 | −0.19 |
| 5 | overexposed | 0.21 | 0.28 | 0.38 | +0.10 |
| 6 | overexposed | 0.09 | 0.17 | 0.18 | +0.01 |
| 7 | high contrast | 0.61 | 0.97 | 0.71 | −0.26 |
| 8 | high contrast | 2.21 | 2.77 | 2.21 | −0.56 |
| 9 | backlit | 2.76 | 2.76 | 2.72 | −0.04 |
| 10 | backlit | 0.88 | 0.95 | 0.77 | −0.19 |
| 11 | flat | 0.79 | 1.83 | 1.91 | +0.08 |
| 12 | flat | 1.29 | 1.67 | 1.59 | −0.08 |
| 13 | portrait | 0.53 | 0.79 | 0.77 | −0.02 |
| 14 | portrait | 0.86 | 1.10 | 0.95 | −0.14 |
| 15 | indoor lamp light | 1.84 | 2.02 | 2.15 | +0.13 |
| 16 | indoor lamp light | 0.80 | 0.89 | 0.94 | +0.05 |
| 17 | forest | 0.65 | 0.86 | 0.78 | −0.08 |
| 18 | warm light | 1.13 | 1.57 | 1.58 | +0.01 |
| 19 | warm light | 0.42 | 1.46 | 1.45 | −0.01 |
| 20 | cool light | 0.95 | 1.00 | 0.95 | −0.04 |
| 21 | cool light | 0.74 | 0.71 | 0.70 | −0.02 |
| 22 | muted colour | 0.99 | 0.78 | 0.71 | −0.07 |
| 23 | muted colour | 0.33 | 0.39 | 0.26 | −0.13 |
| 24 | vivid colour | 2.53 | 2.58 | 2.59 | +0.01 |
| 25 | vivid colour | 4.77 | 5.65 | 5.11 | −0.54 |
| 26 | stage or show | 0.80 | 0.99 | 0.98 | −0.02 |
| 27 | stage or show | 1.50 | 1.50 | 1.28 | −0.21 |
| 28 | animal | 1.36 | 1.35 | 1.19 | −0.15 |
| 29 | animal | 1.07 | 1.44 | 1.49 | +0.05 |
| 30 | ordinary daylight | 0.09 | 0.18 | 0.18 | ±0.00 |
| 31 | ordinary daylight | 0.93 | 0.96 | 0.90 | −0.06 |

The worst five: before #53, 25 (4.77), 9 (2.76), 24 (2.53), 8 (2.21), 4 (2.14); before #70, 25
(5.65), 8 (2.77), 9 (2.76), 24 (2.58), 4 (2.31); main, 25 (5.11), 9 (2.72), 24 (2.59), 8 (2.21),
15 (2.15).

The tree before #53 gives the 2026-11-30 note's "main" column on 29 photos to the hundredth;
photos 9 and 10 read 2.76 and 0.88 here against 2.72 and 0.76 there (median 0.878 against 0.863).
The tree before #70 includes #69's and later changes, so it is not that note's "stage" column.

Exposure's range does not touch these fits: Auto's largest photo Exposure on the 31 is +0.63, and
with ±5 every photo's ΔE and values are unchanged to the last digit.

## Camera video Auto with Exposure to ±5

**Method.** `2026-12-01-camera-video-auto.md`'s round-5 measurement, repeated: the ten clips, each
clip's EV100 from the default-look note's table (clip 25 none), the four frames camera Auto reads,
ΔE_ITP between the sliders' render and the plan's render through the look at 960 px, mean over
pixels and then over the four frames, on a 1000 cd/m² HLG display (linear × 203, clipped at the
peak). p99 and median are of the four frames' luminance in cd/m². The harness reproduces that
note's slider values exactly; its ΔE_ITP is within 0.25 of the note's (clip 8 4.48 here, 4.71
there; clip 9 5.75, 5.86).

| Clip | asked | Exposure | ΔE_ITP | p99 (look 613 / 859) | median (look 78.3 / 76.7) |
|---|---|---|---|---|---|
| 8, ±4 | +4.54 | +4.00 | 4.48 | 558 | 79.1 |
| 8, ±5 | +4.54 | +4.54 | 2.87 | 610 | 77.8 |
| 9, ±4 | +4.38 | +4.00 | 5.75 | 769 | 75.2 |
| 9, ±5 | +4.38 | +4.38 | 4.22 | 869 | 75.2 |

With the plan's Exposure the fit no longer leans on Brightness: clip 8 Contrast 92 → 51,
Brightness 20 → 12, Black Point 0 → 77; clip 9 Contrast 80 → 58, Brightness 15 → 0. Their p99
lands within 0.02 stops of the look's (610 against 613, 869 against 859), where it sat 0.13 and
0.16 stops under. The other eight clips ask at most +3.00 and are unchanged to the last digit.

## A RAW's exposure past ±4

`CIRAWFilter.exposure` has no limit at ±4. On a flat linear DNG at 1 % of white, +3, +4, +5 and
+6 draw 0.057, 0.161, 0.409 and 0.781 (linear): from +4 to +5 it brightens by 1.34 stops, from +3
to +4 by 1.49, the RAW pipeline's own tone shaping (its toe and highlight roll-off), not a clamp.
`EditRenderingTests.exposureIsInStopsToFiveEitherWay` holds both directions to that.

## v90 at launch

A generated catalog of the reference library's shape (2.35 GB;
`OTOS_SCALE_TEST=1 script/check.sh --only CatalogMigrationCostTests`) with Apply Auto on and Auto's
values written into every RAW and video that had no recipe, a tenth of them at Exposure +4: v90
took 537 ms at launch and left 38.3 MB of write-ahead log; the file grew by 8 KB. Its statement
scans `media_asset` once.

## Sources

- Harnesses: temporary test-host suites over the reference set, not committed.
- Reference material: `2026-11-29-auto.md` (the 31 RAWs), `2026-11-30-local-contrast-stage.md`
  (the eval), `2026-12-01-camera-video-auto.md` (round 5), `2026-11-30-default-look-for-camera-hlg.md`
  (EV100 per clip).
