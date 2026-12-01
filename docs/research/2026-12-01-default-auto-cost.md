# Auto applied by default: what it costs

Date: 2026-12-01. Measurements for ADR 0075 (issue #37). Question: Apply Auto reads Auto for
every unedited RAW as enrichment renders it. What does that add per RAW, how long is the
background pass over a library of the reference size, and what does it ask of the machine?

Labels: **[measured]** on the development Mac (M1 Pro, 8 cores, 16 GB, macOS 27) with other
sessions' builds running (1-minute load average 30 at the end of the run); **[estimate]** is
arithmetic on measurements, with its inputs named.

## Method

A temporary harness (not committed) enriched generated RAWs through `MediaEnricher.live`, the
coordinator's own path, scope `.rendering`, one item after another, Apply Auto off then on,
twice each: 12 linear DNGs of 6000 × 4000 (24 MP, three generated scenes, dark, mid and bright,
each copied four times), written by the tests' DNG writer (`RAWFixtures.linearDNG`). It then read
Auto for six of them alone through `LiveEditRenderer.defaultAuto`. CPU time and footprint are the
test host's (`ProcessResourceSample`). No user data was read.

## Result

**[measured]** Per RAW, through enrichment (median of 12, two runs each):

| Apply Auto | Median ms | Range ms | CPU per wall second |
|---|---|---|---|
| off | 236, 256 | 209–307 | 0.83–0.85 |
| on | 1509, 1395 | 1126–2062 | 0.92 |

- Auto adds about 1.2 s per RAW here: the reading's development of the RAW at the preview's
  size (108–889 ms, the first ones paying for Core Image's warm-up), and the fit (741–888 ms,
  10 developments at 128 px and 70–84 renders each, within the twin's bound of 20 developments).
- Footprint: the run's peak, 1,278 MB, was reached with Auto off; with it on, the host settled
  at about 790 MB against about 570 MB off, the same after the second run (no growth: the Auto
  renderer's contexts, held for the next RAW).
- One RAW at a time in the harness used about one core (0.92 CPU-s per second). In the app the
  Auto reading (its own utility queue) and the background render lane are separate, so one RAW's
  reading overlaps another's rendering when enrichment holds several items.

**Linear DNGs develop much faster than camera RAWs** (no demosaic): 236 ms here against a median
976 ms for 31 camera ARWs through the same renderer (`docs/research/2026-11-30-raw-default-look-cost.md`).
**[estimate]** For camera RAWs the reading's development costs about what the render does (about
1 s, RAW9 costs the same at 512 px as at 2560 px, `docs/research/2026-11-30-raw-default-look-cost.md`) and the fit 0.66–1.59 s
(`docs/research/2026-11-29-auto.md`): about 2–2.5 s added per RAW.

## At the reference size

The reference library's shape (`ReferenceShapedCatalog`, 166,990 rows) holds 6,074 RAWs in its
folder library, 464 on a camera and 10,906 on an Immich account. Otos renders the folder's and a
camera's RAWs; an account's show the server's images until Otos renders them (ADR 0046 §7).

- **[estimate]** The first launch after the update reads Auto for about 6,500 RAWs once, in the
  background: about 2 h 10 min of added work at the 1.2 s measured here, about 3.6–4.5 h at the
  2–2.5 s estimated for camera RAWs, less where readings overlap renders.
- Every grid thumbnail stays painted until its RAW is drawn with Auto (ADR 0006); nothing waits on
  the pass.
- **[measured]** v88 on a generated catalog of the reference library's shape (2.35 GB;
  `OTOS_SCALE_TEST=1 script/check.sh --only CatalogMigrationCostTests`): 364 ms, 18.3 MB of
  write-ahead log, the file's size unchanged.

## Limits

- Generated linear DNGs, not camera RAWs: their development is about four times cheaper; the
  camera estimate rests on the earlier research's ARW measurements.
- One Mac, under other sessions' load.
