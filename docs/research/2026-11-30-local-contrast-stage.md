# The local contrast stage in Otos: playback cost and Auto's fit (2026-11-30)

Measurements for ADR 0072 and APP-107, the increment that puts Highlights and Shadows on the local
Laplacian tone mapper of `2026-12-01-local-contrast-for-hdr-video.md`. Measured on the M1 Pro
(8 performance and efficiency cores, 16 GB) with macOS 27, inside Otos's test host, while other
sessions' builds ran: every number carries the 1-minute load average it was taken at.

## Result

- **4K60 HLG plays with the stage on.** Through Otos's own composition (`VideoEditComposition`,
  `ImageRenderer.applying`), the stage adds 3.3–4.0 ms per 3840×2160 frame at load 86, against
  a 16.7 ms frame budget, and playback at 1× delivered as many frames with it as without.
- **Auto's photo fit is a little further from Apple's look.** On the 31 reference RAWs its
  median ΔE rose from 0.86 to 0.97, its mean from 1.12 to 1.37; 23 photos got worse, by up to
  1.44. Starting Shadows at 0, 2.5 times the iterations, or extra starts recovered nothing: the
  chain no longer has the global shapes Apple's look is made of (below). The fit's time did not
  grow once Core Image stopped waiting for the stage's inputs.

## Playback

Two of the reference set's Sony clips (3840×2160, 59.94 fps, HEVC 4:2:2 10-bit, BT.2020 HLG: a
backlit car interior and a high-contrast scene), each drawn through Otos's composition with
Exposure +0.01 (so the frame is composed without the stage) and again with Exposure +0.01,
Shadows +100 and Highlights −30 (the stage on), each twice in turn.

| | backlit | high contrast | load |
|---|---|---|---|
| Throughput, ms per frame (240 frames, `AVAssetReaderVideoCompositionOutput`, RGBA half), without | 5.99, 5.91 | 5.98, 5.90 | 85.8–87.1 |
| with | 9.23, 10.01 | 9.26, 9.34 | 85.4–87.1 |
| Real time, frames delivered in 8 s at 1× (`AVPlayerItemVideoOutput` polled every 2 ms), without | 450 of 465, 465 of 468 | 458 of 464, 464 of 467 | 79.8–88.9 |
| with | 465 of 468, 462 of 467 | 457 of 467, 459 of 468 | 79.8–89.4 |

The stage costs about three times the 1.2 ms the proof of concept measured on its own decode
path. In Otos it is two Core Image nodes: the analysis needs the picture rendered at full
resolution as its input (the chain before it runs once for the analysis and again for the
apply), and Core Image's per-node work around a `CIImageProcessorKernel` is its own. Nothing
was lost to it in real time; the losses without it are the decoder's (the proof of concept saw
the same on these 4:2:2 clips).

**The input wait.** A `CIImageProcessorKernel`'s `synchronizeInputs` is true by default: Core
Image waits on the CPU for its inputs' GPU work before calling it. The stage only encodes into
Core Image's own command buffer, so it does not need that. Rendering 17 candidates of 128 px
together, as Auto's fit does, cost 46 ms with the wait and 23 ms without, against 2 ms with no
stage (load about 160). An empty kernel cost about as much as the real one, so the rest is
Core Image's per-node overhead, not the analysis.

## Auto's photo fit

The 31 RAWs of `2026-11-29-auto.md`, read through the edit pane's own path
(`LiveEditRenderer.autoAdjustment`) with main's Highlights and Shadows (`CIHighlightShadowAdjust`
and the Highlights-up curve) and with the stage. ΔE is the fit's own: mean CIELAB at 128 px
against Apple's look.

| # | scene | main | stage | change |
|---|---|---|---|---|
| 1 | underexposed | 0.35 | 0.36 | +0.02 |
| 2 | underexposed | 0.35 | 0.36 | +0.01 |
| 3 | night | 0.88 | 1.26 | +0.38 |
| 4 | night | 2.14 | 2.12 | −0.02 |
| 5 | overexposed | 0.21 | 0.28 | +0.06 |
| 6 | overexposed | 0.09 | 0.17 | +0.08 |
| 7 | high contrast | 0.61 | 0.75 | +0.14 |
| 8 | high contrast | 2.21 | 3.59 | +1.37 |
| 9 | backlit | 2.72 | 2.63 | −0.09 |
| 10 | backlit | 0.76 | 0.97 | +0.21 |
| 11 | flat | 0.79 | 1.82 | +1.03 |
| 12 | flat | 1.29 | 1.67 | +0.37 |
| 13 | portrait | 0.53 | 0.81 | +0.28 |
| 14 | portrait | 0.86 | 0.94 | +0.08 |
| 15 | indoor lamp light | 1.84 | 2.49 | +0.65 |
| 16 | indoor lamp light | 0.80 | 0.87 | +0.07 |
| 17 | forest | 0.65 | 0.87 | +0.22 |
| 18 | warm light | 1.13 | 1.51 | +0.39 |
| 19 | warm light | 0.42 | 1.46 | +1.04 |
| 20 | cool light | 0.95 | 0.96 | +0.01 |
| 21 | cool light | 0.74 | 0.70 | −0.04 |
| 22 | muted colour | 0.99 | 0.61 | −0.38 |
| 23 | muted colour | 0.33 | 0.34 | +0.02 |
| 24 | vivid colour | 2.53 | 2.38 | −0.15 |
| 25 | vivid colour | 4.77 | 6.21 | +1.44 |
| 26 | stage or show | 0.80 | 0.99 | +0.19 |
| 27 | stage or show | 1.50 | 1.41 | −0.09 |
| 28 | animal | 1.36 | 1.32 | −0.03 |
| 29 | animal | 1.07 | 1.46 | +0.39 |
| 30 | ordinary daylight | 0.09 | 0.18 | +0.10 |
| 31 | ordinary daylight | 0.93 | 0.89 | −0.04 |

Median 0.863 → 0.968, mean 1.119 → 1.367. At 512 px, Otos's preview against Apple's look on
the preview: median 1.006 → 1.108, mean 1.284 → 1.556. Renders: median 74 → 71.

**Not the search.** On the 12 photos that got worse, four searches (their median ΔE; main 0.98):
as shipped 1.48, Shadows started at 0 rather than Apple's shadow amount 1.51, 25 iterations
rather than 10 1.46, and an extra start with Shadows and Highlights at 0 1.48. Fit time, median:
1.9, 2.8, 3.7 and 5.1 s (load 60–120).

**The shapes the chain lost.** Apple's Auto returns `CIHighlightShadowAdjust` at radius 0: a
global shadow curve. Main's Shadows was that filter, so the fit reproduced Apple's shadows
exactly. Main's Highlights up was a global curve lifting the upper tones most (0.75 → +0.14 at
+100); the fits that lost most had used it heavily (+39 to +60 on main: photos 11, 19, 25), and
Brightness's symmetric bend cannot stand in for it. The stage's gains are local, so neither
shape is in the chain any more.

## Sources

- Measurements: temporary test-host harnesses over the reference set, not committed; the
  numbers above are their output.
- Apple, `CIImageProcessorKernel.synchronizeInputs` and `CIHighlightShadowAdjust`, Core Image
  documentation.
