# The camera rendering stage's cost (2026-12-01)

What the default look's stage for a camera's neutral HLG and log video costs (ADR 0074,
APP-111): a clip's plan, a 4K frame through the composition, and a poster. Measured on an
Apple M1 Pro (8 cores, 16 GB) in the test build (`-Onone` Swift; Metal and Accelerate are
optimized whatever the build), with a temporary harness that was not committed, on a reference
set of 36 camera HLG clips: 33 trimmed copies (3840 × 2160, 59.94 fps, no timed metadata, so
no recorded exposure) and 3 camera originals (with EV100 from their timed metadata).

## A clip's plan

Four frames read, S5–S8 made. Per clip, the whole plan (`CameraRenderingPlanner.plan`):

| Rule | Clips | Median | Slowest |
| --- | --- | --- | --- |
| Bounded lift | 36 | 1.0 s | 2.2 s |
| Scene key | 36 | 1.2 s | 2.3 s |

The plan's log line (`op=cameraRendering.plan phase=made`) splits it: reading the four frames
0.55–0.67 s; 12–20 statistics passes over the 2.07 million pooled samples, 0.2–0.4 s in all;
0–16 local contrast analyses (one per strength the searches try, four frames each), about
50 ms per strength. Most clips need no analysis at all: their p5 and p99 are within the targets
at the exposure.

The first version took 6.3 s to read and 14–67 s to fit the same clips: per-pixel Swift loops
(the footprint means over eight million pixels a frame), a full sort of the pooled samples for
every statistic, and a half-float conversion of each uploaded grid. Vectorized with Accelerate
(`vForce`, `vDSP`, `vImageHistogramCalculation_PlanarF` for the order statistics, within
4·10⁻⁵ stops of the exact ones on two million samples) and with one command queue for the
planner, they are the numbers above. The memo (`CameraRenderingPlans`) keeps a plan for the
process, so a clip pays it once per launch.

## A 4K frame through the composition

240 frames of a 3840 × 2160 59.94 fps clip read through `AVAssetReaderVideoCompositionOutput`
(decode, compose, 10-bit 4:2:0 out), two runs each:

| Composition | ms per frame | Frames per second |
| --- | --- | --- |
| An exposure edit, no look | 3.8–4.2 | 240–265 |
| The look | 4.0–5.9 | 169–253 |
| The look and an exposure edit | 5.4–6.1 | 164–186 |

The look adds about 1–2 ms a frame; playback at 59.94 fps has 16.7 ms.

## A poster

A poster at the stored preview's size (2560 px) of a clip whose plan is not yet made: 1.1 s,
against 74 ms for an edited clip without the look; the difference is the plan, which the clip's
later posters and its player share.

## Conclusions

- The stage fits real-time 4K playback with room to spare; no frame cache or lower-resolution
  analysis is needed.
- A plan costs about a second per clip and is made once per process; enrichment pays it once
  per camera clip when the look turns on (v88 releases their posters).
- `CameraRenderingTests.aFramesStageIsBoundedWhateverItsSize` is the deterministic twin: the
  analysis grid stays 960 × 540 for 4K and 8K frames, at 16 levels, from four frames.
