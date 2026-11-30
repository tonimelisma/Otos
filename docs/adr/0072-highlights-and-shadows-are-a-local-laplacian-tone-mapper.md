# 0072. Highlights and Shadows are a local Laplacian tone mapper

- Status: accepted
- Date: 2026-11-30

## Context and problem

Highlights and Shadows were Core Image's `CIHighlightShadowAdjust` plus, for Highlights up, a
`CIToneCurve` ending at (1, 1). The filter does nothing for its first four steps and then jumps
(issue #16), and the curve flattens every HDR value above reference white to reference white
(issue #17). The owner decided (2026-11-30) that neutral camera HLG gets local contrast as part of
its rendering and that Auto sets it through Highlights and Shadows (tracking issue #37). A local
Laplacian tone mapper ran at about 1.2 ms per 4K frame with no halos and no flicker in a proof of
concept (`docs/research/2026-12-01-local-contrast-for-hdr-video.md`). This ADR also records the
third-party code the stage ports (ADR 0001). Requirement: APP-107.

## Decision drivers

- Every step of either slider changes the picture, in proportion.
- An HDR frame's highlights are never clipped at reference white or pushed above the peak.
- No halos at strong edges; no flicker over a video's frames.
- One stage for photos and video, SDR and HDR, in the chain every surface renders through
  (ADR 0036, ADR 0065), stateless, since `VideoEditCompositor` renders frames concurrently.
- 4K60 HLG playback keeps its frames.
- No new dependency in the build; Apple-native frameworks where they serve.

## Considered options

### A local Laplacian on log luminance, ported from Halide, at a bounded grid (chosen)

- Good: the PoC measured no halos, gains stable to 0.001–0.007 stops a frame where the picture
  is still, and 1.2 ms per 4K frame on an M1 Pro. The two halves of its gain map directly onto
  the two sliders, linearly. The peak guard makes #17 impossible by construction. Halide's
  generator is MIT; its algorithm is a published paper (Paris, Hasinoff and Kautz 2011).
- Bad: about 300 lines of Metal compute and a `CIImageProcessorKernel`, compiled from source at
  runtime, that Otos maintains. The look differs from `CIHighlightShadowAdjust`'s, so Auto's fit
  aims at Apple's look with a different instrument.
- Failure modes: a kernel that fails to compile is logged once
  (`op=localContrast.kernel outcome=failed`) and leaves pictures unedited by these two sliders.

### Keep `CIHighlightShadowAdjust`, remapping the slider past its dead zone, and extrapolate the curve

- Good: no new code beyond a mapping; the look Apple's Auto uses.
- Bad: the filter is one blur scale (its radius), haloes at strong edges, and on HDR expands
  highlights (2.0 became 3.49 at highlight amount 0.5, measured): it is not an HDR tone mapper.
  A remap only hides the jump at its edge.
- Failure modes: HDR highlights pushed past the peak and clipped; halos around backlit subjects.

### A bilateral or guided-filter base/detail split (single scale)

- Good: simpler, one filter pass.
- Bad: one spatial scale: small regions or large regions, not both; the guided filter alone
  haloes at strong edges, which the local Laplacian's pyramid avoids.
- Failure modes: halos at window frames, the case HDR local contrast exists for.

### Temporally coherent video tone mapping (Aydin et al. 2014, Eilertsen et al. 2015)

- Good: designed for video.
- Bad: patented; and the PoC measured smoothing over time to add up to 0.33 stops of lag on fast
  motion without making still pictures steadier.
- Failure modes: a gain that trails a pan, needing per-player state reset on every seek.

## Decision

One stage, `LocalContrast`, replaces `CIHighlightShadowAdjust` and the Highlights-up curve in
`ImageRenderer.applying`, where `CIHighlightShadowAdjust` stood (after Contrast and Saturation,
before Vibrance), so the edit pane, stored previews, the video compositor, posters and exports
all share it.

- **Analysis** (`LocalContrastAnalysis`, a `CIImageProcessorKernel`) reads the picture at full
  resolution up to 3840 pixels long (a larger one scaled down to that first, so its input never
  exceeds a Metal texture's 16384 pixels) and averages its log RGB and log luminance onto a grid
  whose long edge is 960 pixels
  (a 4K frame's quarter resolution), or the picture's own when smaller. On it, Metal compute
  kernels ported from Halide's `apps/local_laplacian` build the 8-level (K = 8) processed
  pyramid with the remap r(d) = 0.4·d + 0.6·tanh(d) in stops (σ = 1 stop), deep enough that the
  coarsest level is about 8 pixels long, and compress the coarsest level about the frame's
  log-mean too. The gain, in stops, is `S·max(Δ, 0)·w + H·min(Δ, 0)`: S = Shadows/100,
  H = −Highlights/100, w a black guard from 0 at 13 stops below the peak to 1 at 10. MPS's
  guided filter fits it per grid texel as a linear function of the texel's log RGB.
- **Apply** (a Core Image kernel) evaluates that function at each pixel's own log RGB, limits a
  positive gain G by the pixel's headroom h below the peak through G·h/(G + h), and multiplies
  R, G and B by 2^G.
- **The peak** is the source's content headroom as Core Image reports it before exposure (4.93
  for HLG), 1 when it reports none above 1. `AutoAdjustmentFit.cached` keeps the headroom a
  bitmap drops.
- **Core Image does not wait for the analysis's inputs** (`synchronizeInputs` false): it only
  encodes into Core Image's command buffer, and the wait doubled the cost of Auto's renders.
- **No temporal state**, and a bounded grid, so a frame, a seek, a poster and an export get one
  look, and a preview and an export of one photo the same gain.
- **Attribution**: the ported kernels name Halide and its MIT licence; the licence is
  `OtosKit/Resources/Licenses/Halide-LICENSE.txt`, listed in that folder's README. The code is
  ported, not linked: Otos's build gains no dependency.

## Consequences

- Highlights and Shadows work the same on every surface and every dynamic range; HDR Auto can
  use them.
- A grid of fixed size makes a preview's look an export's; the analysis's cost does not grow with
  the picture (8K or a 24 MP photo costs what 4K does), only the apply pass does.
- Shadows lifts the noise of the regions it lifts as much as a brighter exposure would: the gain
  is smooth, so signal-to-noise is unchanged (PoC, shadow noise).
- Auto's photo fit aims at Apple's look, which contains a global shadow curve
  (`CIHighlightShadowAdjust` at radius 0) that the chain no longer has, nor the global
  upper-tone curve Highlights up was. On the 31 reference RAWs its median ΔE rose from 0.86 to
  0.97 (up to +1.44 on one photo); other starts and more iterations recovered nothing
  (`docs/research/2026-11-30-local-contrast-stage.md`). Its time did not grow.
- 4K60 HLG keeps its frames: the stage adds 3.3–4.0 ms per 4K frame in Otos's composition (load
  86), and playback at 1× delivered as many frames with it as without.
- An HDR video's Auto sets Shadows +100 and Highlights −30 (`HDRMatch.localContrast`) and fits
  Exposure, Brightness and Black Point with them in place.
- Forbidden: per-player or per-clip state in the stage, and a second Highlights or Shadows
  implementation for a surface.

## Confirmation

- `HighlightsAndShadowsTests` (APP-107): every step of either slider changes the picture, more
  with each step; HDR highlights keep their p99 and p99.9 and never pass the peak, also through
  an HLG clip's composition; a flat region gets an even gain that changes sign across an edge.
- `LocalContrastTests` (APP-107): the analysis grid is bounded (the cost's deterministic twin,
  ADR 0043); one look at every size; neutral is the identity.

## Retirement proof

An Apple framework stage that, on the same tests, has no dead zone, keeps HDR highlights under
the peak, keeps a flat region's gain even without halos, and costs no more on 4K60 HLG.

## Reversal plan

Restore the two filters in `ImageRenderer.applying` and delete `LocalContrast.swift`; the
recipe's values keep their range, so no stored recipe changes. Issues #16 and #17 reopen.
