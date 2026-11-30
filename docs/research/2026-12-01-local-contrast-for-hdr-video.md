# Local contrast for HDR video: a local Laplacian tone mapper at quarter resolution

Date: 2026-12-01. Proof of concept for stage 3c of tracking issue #37 (local contrast for neutral
camera HLG), following "Local contrast" in `2026-11-30-hlg-video-rendering.md`. Question: can a
local tone mapper lift shadow regions and hold highlight regions of 4K 59.94 fps HLG live on Apple
silicon without halos or flicker, and what should replace `CIHighlightShadowAdjust` behind the
Highlights and Shadows sliders (issues #16 and #17)?

Labels as in the HLG rendering note: **[measured]** run for this note on an M1 Pro (14-core GPU,
16 GB) with macOS 27, standalone Swift and Metal outside Otos; **[3rd]** third-party code or
pages; **[paper]** peer-reviewed. The machine ran other sessions' builds throughout, so every
timing carries the 1-minute load average it was taken at. Inputs were the local copies of the
reference set's Sony HLG clips (3840×2160, 59.94 fps, HEVC 4:2:2 10-bit, BT.2020 HLG).

## Result

- **[measured]** On the six reference clips, judged on SDR renderings of the HLG stills, the tone
  mapper does what was asked. Shadow regions lift: a backlit car interior's gain averages
  +0.35 stops, and faces in front of windows lift visibly. Bright regions hold, and night stays
  night.
- **[measured]** It shows no halos. No strong edge reversed its sign on four test frames (15,000
  to 284,000 edges each), and the gain map steps within one pixel at a 7-stop synthetic edge.
- **[measured]** On top of what a player already does, it costs 1.2 ms of GPU time per 4K frame
  at K = 8 (2.5 ms at K = 16) at load 23, against a 16.7 ms frame budget. In real-time playback
  it cost no frames.
- **[measured]** Without any temporal smoothing, the gain is stable where the picture is still.
  It moves a mean of 0.001–0.007 stops per frame there (99th percentile 0.015–0.039). The
  exponential filter does not reduce that: 0.002–0.008, 99th percentile 0.023–0.051. It only
  makes the gain lag a moving picture, by a mean 0.04–0.17 stops and up to 0.33.
- Recommendation: build it as one Core Image stage that replaces `CIHighlightShadowAdjust` and
  the Highlights-up tone curve for every image and video. Shadows and Highlights scale its two
  halves linearly, which fixes #16 and #17 by construction. Run it per frame, with no temporal
  state.

## The algorithm

All in one Metal command buffer per frame, after decode:

1. **Decode and normalise.** The 10-bit Y′CbCr is read at full resolution and converted with
   BT.2020 NCL to R′G′B′. HLG's inverse OETF gives scene light E. HLG's OOTF for a 1000-nit
   display (system gamma 1.2) gives display light normalised to the peak: Fd = E·Ys^0.2, with Ys
   the BT.2100 luminance of E. Everything is then in log2 stops below the peak. The working
   domain u maps −14…0 stops to 0…1, so reference white (203 nits) sits at −2.3 stops.
2. **Quarter-resolution guide.** Each 960×540 texel holds the mean over its 4×4 block of
   u(Fd_R), u(Fd_G), u(Fd_B) and u(Y). A mean of logs is a geometric mean, which keeps a small
   specular from dominating its block.
3. **Local Laplacian on log luminance.** This is a port of Halide's `apps/local_laplacian`
   ([generator](https://github.com/halide/Halide/blob/main/apps/local_laplacian/local_laplacian_generator.cpp),
   MIT; **[3rd]**), the fast K-level form of Paris, Hasinoff and Kautz's local Laplacian filter
   ([SIGGRAPH 2011](https://people.csail.mit.edu/sparis/publi/2011/siggraph/); **[paper]**).
   It builds a processed Gaussian pyramid of K remapped copies of u (eight levels at quarter
   resolution, top level 8×5) and a Gaussian pyramid of u. Each output Laplacian coefficient
   is interpolated between the two remapped copies that bracket the input's Gaussian value.
   The downsample is Halide's [1 3 3 1] and the upsample is bilinear, both done as hardware
   bilinear taps. Two changes from Halide:
   - **An HDR remap in stops.** r(d) = β·d + (1 − β)·σ·tanh(d/σ), with d the difference from
     the level in stops. Its slope is 1 near the level, so detail is kept, and β far from it,
     so differences between regions are compressed. It is smooth, odd and monotonic. Halide's
     α·d·e^(−d²/2) boosts detail instead; boosting detail would amplify noise and is not
     wanted here.
   - **The coarsest residual is compressed too.** Halide keeps the top level as it is. On a
     synthetic half-dark (−9 stops), half-bright (−2) frame, that leaves a 1.3-stop ramp of gain
     across 800 px inside each flat half: a low-frequency halo. Compressing the top level with
     the same remap about the frame's log-mean makes each flat region's gain uniform to within
     0.16 stops (dark side) and 0.26 stops (bright side).
4. **Gain, shaped.** The raw gain is Δ = out − in, in stops; it is positive in regions darker
   than their surroundings. The applied gain is G = S·max(Δ, 0)·w + H·min(Δ, 0), with Shadows
   scale S, Highlights scale H and a black guard w. The guard ramps the lift from 0 at −13
   stops to full at −10 stops, measured on the region's level (input pyramid level 3, 32×32
   4K pixels), so the noise floor is not lifted.
5. **Over time.** An exponential filter on the quarter-resolution gain, factor 0.065 per frame
   (a 0.25 s time constant at 59.94 fps). It resets when the mean |change of u| between frames
   exceeds 1 stop (a scene cut). The change is summed on the GPU, so the CPU never waits.
6. **Guided upsample.** `MPSImageGuidedFilter.encodeRegression` fits the gain at quarter
   resolution to the guide's log RGB (kernel diameter 5, ε = 1.3·10⁻³ in u², about
   0.5 stops). Its coefficients are sampled bilinearly at full resolution. The reconstruction,
   G = a·u(Fd_RGB) + b, is fused into the final pass: MPS's own `encodeReconstruction` would
   need a full-resolution guide texture first, and that costs 1.7–2.0 ms more.
7. **Apply and encode.** The gain is applied equally to R, G and B in display light. A display
   gain of 2^G is 2^(5G/6) on scene light under HLG's system gamma, so E is scaled by that
   before the OETF. **Peak guard:** a positive gain is limited by the pixel's headroom
   h = −log2(max(Fd_R, Fd_G, Fd_B)) through G·h/(G + h). That is smooth, at most min(G, h) and
   0 at the peak, so no pixel is pushed above the peak. Output is 10-bit Y′CbCr with the
   chroma co-sited left, through a [1 2 1] filter.

**[measured]** With the gain forced to 0, the decode and re-encode round trip returns the source
codes within a mean 0.03 codes for luma and 0.3 for chroma, 10-bit. The worst luma difference
is 24 codes, where out-of-range R′G′B′ is clamped.

Parameters used for the stills and clips: K = 16, J = 8, σ = 1 stop, β = 0.4, Shadows 1.0,
Highlights 0.3, black guard −13 to −10 stops, temporal factor 0.065. Highlights 0.5 visibly
dimmed a night scene's torch pools; 0.3 holds them.

**[measured]** K = 8 against K = 16 on two 4K frames differs by a mean 1.0–1.4 codes in 10-bit
luma (p99 3–5, max 16). On the synthetic edge every gain is within 0.03 stops. K = 8 is enough.

## Cost

GPU time from the command buffers' `gpuStartTime`/`gpuEndTime`, medians over 50–110 frames of
a 4K clip.

| Stage (K = 16) | GPU ms, load 164–192 | Note |
|---|---|---|
| Quarter guide (reads the 4K Y′CbCr) | 0.64 | |
| Local Laplacian, 960×540, 8 levels | 0.61 (K = 8: 0.44) | |
| Gain shaping, cut metric, exponential filter | 0.14 | |
| MPS guided regression, 960×540 | 0.37 | |
| Apply and encode 4:2:2 Y′CbCr | 2.95 | the export path |
| Whole chain, one command buffer | 4.6–5.0 (p90 6.4–8.2, p99 7.5–9.8) | |

At load 23 on the same clip:

| | K = 16 | K = 8 |
|---|---|---|
| Quarter guide | 0.54 | 0.43 |
| Local Laplacian | 0.51 | 0.28 |
| Gain, cut metric, filter | 0.10 | 0.09 |
| MPS regression | 0.32 | 0.26 |
| Apply and encode Y′CbCr | 2.47 | 2.17 |
| Whole chain (p90, p99) | 3.91 (6.60, 7.55) | 3.33 (4.40, 7.26) |
| Analysis in one command buffer (p90) | 2.11 (2.60) | 1.10 (1.42) |
| Decode to RGBA16F without / with the gain | 0.73 / 1.14 | 0.62 / 0.72 |
| **Added on a player's path** | **2.5** | **1.2** |

- **[measured]** A player draws a frame anyway, so the cost that matters is what the stage adds.
  Decoding Y′CbCr to extended-linear RGBA16F, the form a Core Image player renders, is the
  baseline; the same pass applies the gain. "Added" is the analysis plus the difference between
  the two passes. At load 120–164 it was 3.1 ms at K = 16.
- **[measured]** At K = 16 the analysis's stages sum to 1.5–1.8 ms when committed separately,
  but take 2.1–2.6 ms in one command buffer. Merging its 16 compute encoders into one did not
  change that. The cause is not established; at K = 8 the two agree (1.06 against 1.10 ms).
- **[measured]** Real-time playback ran AVPlayer with an AVPlayerItemVideoOutput polled every
  2 ms; the whole chain (K = 16, Y′CbCr out) ran on each new frame.
  - At load 23–41, decode alone delivered 461 and 431 of the two clips' 480 frames; with the
    chain, 462 and 430. GPU time per frame was median 5.0–5.1 ms, p99 8.0–9.5 ms, none over
    16.7 ms.
  - At load 100–110, decode alone delivered 428 and 462; with the chain, 414 and 461. GPU time
    was median 5.8–6.0 ms, p99 12.0–14.8 ms, with 1–4 frames over 16.7 ms.
  - Decode alone does not deliver every frame of these 4:2:2 HEVC clips on this machine even
    at load 23. Why was not investigated; the chain does not add to the loss.

## Halos

- **[measured]** Synthetic: one half of the frame 7 stops brighter than the other, both with
  ±0.25-stop texture. The full-resolution gain steps from +1.29 to −0.91 stops
  between neighbouring pixels at the edge (Shadows 1, Highlights 0.5): nothing bleeds across.
- **[measured]** Real frames (backlit car interior, two high-contrast frames, night): the test
  takes every pixel pair 6 px apart whose input differs by more than 80 codes. None reversed
  its sign in the output, and 0.00–0.87% lost more than half their contrast. The largest share
  was in the night frame, where torch pools sit on near-black.
- **[measured]** By eye at full resolution, hair against a bright window keeps its strands and
  shows no bright or dark rim.

## Flicker

The quarter-resolution gain map, in stops, frame to frame:

| Clip (240 frames) | Raw | Raw, unchanged pixels | Smoothed | Smoothed, unchanged pixels | Smoothed lag behind raw |
|---|---|---|---|---|---|
| Indoor, static camera | 0.010, 0.165 | 0.001, 0.015 (70%) | 0.002, 0.035 | 0.002, 0.025 | 0.035, 0.048 |
| Backlit car interior, still | 0.011, 0.138 | 0.003, 0.018 (62%) | 0.004, 0.042 | 0.002, 0.028 | 0.051, 0.109 |
| Daylight, pan | 0.065, 0.517 | 0.004, 0.035 (25%) | 0.007, 0.036 | 0.003, 0.023 | 0.097, 0.124 |
| Daylight, fast motion | 0.043, 0.649 | 0.007, 0.039 (46%) | 0.011, 0.063 | 0.008, 0.051 | 0.158, 0.246 |

Each cell is the mean |change| over frames and the mean over frames of each frame's 99th
percentile, in stops; the lag column is mean and maximum. The percentage is the share of the
frame that was unchanged. Over all 480 frames, the fast-motion clip's lag reached 0.33 stops,
a dark lake pan's 0.12, and an indoor-with-window clip's 0.09.

"Unchanged pixels" are those whose input log luminance moved less than 0.05 stops since the
previous frame. A gain change there is flicker; anywhere else the gain is following the
content, as it should. Without smoothing, the gain where nothing changed moves about 0.1–0.7%
of luminance per frame on average and 1–3% at the 99th percentile, as much as with smoothing.
Smoothing makes the moving parts' change about ten times smaller, but only because the gain
lags behind them, by up to a third of a stop on fast motion. A lagging gain lands on the wrong
content: on a pan, a region leaving a bright window keeps that window's darkening for a
quarter of a second. The side-by-side clips come in both forms ("side by side" smoothed, "side
by side, no smoothing") so the difference can be judged by eye.

**[measured]** Scene cuts were tested by splicing two clips at frame 120. The reset fired on
the splice frames, at a mean change of 3.56 and 2.69 stops, and on no other frame. The largest
in-shot change on those clips was 0.51 stops, on a pan. But the fast-motion clip's 99th
percentile over 480 frames was 1.04 stops, so a 1-stop threshold also resets on about 1% of
frames of fast motion. A false reset only drops the smoothing for one frame, but it shows the
threshold is a guess that a time constant then depends on.

## Shadow noise

**[measured]** Noise was taken as the high-pass standard deviation of Y′ codes in flat 32×32
blocks: the darkest tenth of a frame's blocks, flattest half of those.

| Frame | Dark flat: mean code before → after | Noise before → after |
|---|---|---|
| Backlit car interior | 144 → 181 | 4.27 → 6.18 (×1.45) |
| High contrast, indoor with window | 116 → 129 | 5.03 → 6.29 (×1.25) |
| High contrast, outdoor | 142 → 165 | 5.17 → 6.64 (×1.28) |
| Night | 84 → 85 | 16.2 → 14.5 (×0.89) |

Noise grows exactly with the signal above black: in the backlit frame, 80 → 117 codes above
black is ×1.46 against noise ×1.45. The gain is smooth, so signal-to-noise is unchanged and the
guided reconstruction adds no noise of its own. Lifted shadows show their noise as much as a
brighter exposure of the same shot would. In the night frame's near-black, noise swings by more
than σ = 1 stop in log, so the filter treats it as edges and compresses it slightly; it also
flattens real texture there by the same amount.

## Not reused, not done

- Aydin et al. 2014 and Eilertsen et al. 2015 (temporally coherent local tone mapping) are
  patented and not implemented. The temporal step is a plain exponential filter.
- Patent status of local Laplacian filtering itself: two searches found the papers and no
  patent. That does not clear it, so it is unverified.
- Halide's code is MIT; the port's kernels carry its attribution. The repository has no licence
  file, which permissive code allows.
- Not measured: Apple silicon other than the M1 Pro, an idle machine, other makers' HLG, PQ
  sources, SDR stills, and viewing on an HDR display. The stills and side-by-side clips were
  judged on SDR renderings; the owner judges them on an HDR display.

## Recommendation for Otos

1. **One local-contrast stage for every image and video**, replacing `CIHighlightShadowAdjust`
   and the Highlights-up `CIToneCurve` in `ImageRenderer.applying`. It is the same algorithm:
   the analysis runs at quarter resolution through a `CIImageProcessorKernel` (Metal compute
   and MPS inside the Core Image graph) and yields a quarter-resolution coefficient image. A
   `CIKernel` samples that image and applies the gain within the existing chain. In Otos the
   stage reads what the chain hands it, Core Image's extended linear with 1.0 at reference white
   and after the look (stage 3b), rather than decoding HLG itself: the peak in step 1 becomes the
   frame's headroom (4.93 for HLG), and an SDR still uses the same stage with its peak at 1.0.
2. **The sliders scale the two halves of the gain linearly.**
   - Shadows −100…100 sets S = Shadows/100 on the lifting half: negative darkens regions darker
     than their surroundings.
   - Highlights −100…100 sets H = −Highlights/100 on the darkening half: negative darkens
     regions brighter than their surroundings, positive brightens them up to the peak guard.
   - Every step changes the picture in proportion, so there is no dead zone (#16). A positive
     gain stays below the peak and keeps values above reference white on a smooth, increasing
     map, so HDR highlights are never clipped at reference white (#17). Both issues' acceptance
     tests carry over.
3. **Fixed parameters**: K = 8, J = 8 at quarter resolution, σ = 1 stop, β = 0.4, the top-level
   compression, the black guard at −13…−10 stops, and the peak guard. Auto for neutral camera HLG
   (stage 3c) sets Shadows and Highlights; this note's stills used the equivalent of
   Shadows +100 and Highlights −30.
4. **No temporal state.** The per-frame gain is as stable as the smoothed one where the picture
   is still, and smoothing only adds lag. A stateless stage also fits how Otos renders video:
   `VideoEditCompositor` renders frames concurrently and shares nothing between them, and a
   seek, a scrub, an export and a poster frame each get the same frame's look without a
   history. Smoothing would need ordered per-player state, reset on every seek, and a cut
   threshold that misfires on fast motion. If the owner sees pumping in the no-smoothing
   clips, the fix belongs in the analysis (a larger σ or a coarser top level), not in time.
5. **Before building**: the owner's look at this round's stills and clips on an HDR display;
   a patent check on local Laplacian filtering; and timing on the lowest Apple silicon Otos
   supports.

## Artefacts

- The six clips judged: backlit (car interior with bright windows), high contrast outdoors
  (climbing frame against a bright hedge and sky), high contrast indoors in front of a window,
  night (torch light), ordinary daylight (a pan) and portrait (faces in a crowd). Each has
  before-and-after 10-bit BT.2020 HLG HEIC stills at 3840×2160 and two 5 s side-by-side HEVC
  Main 10 HLG movies at 3840×1080, original on the left: one with the temporal filter, one
  without. They are in the reference set's
  "Local contrast round 1" folder, outside the repository. Their tags were read back
  (exiftool, ffprobe).
- The prototype (one Swift file and one Metal file) is scratch code outside the repository.
