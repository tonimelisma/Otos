# A default look for neutral camera HLG: three rounds against the iPhone's targets

Date: 2026-11-30. Proof of concept for tracking issue #37, open question 2 of
`2026-11-30-hlg-video-rendering.md` ("the default look by eye"). Question: what does a look
need, on top of a fixed tone-and-colour recipe, to bring neutral camera HLG to the brightness,
contrast and colour an iPhone records? The owner judges the stills by eye; this note records
what each round rendered, why, and what it measured. It gives no opinion on which looks best.

Labels as in the HLG rendering note: **[measured]** run for this note on the development Mac
with scratch tools outside Otos (NumPy on scene-linear BT.2020, a Swift tool writing 10-bit HLG
HEIC); **[3rd]** third-party code.

## Result

- **[measured]** The parent note's starting recipe (an S-curve on luminance about 18 % grey,
  chroma in Oklab, gamut compression) keeps hue and grey, but with grey on BT.2408's 26 cd/m²
  every round-1 frame stays far darker than an iPhone's: daylight medians 8–22 cd/m² against the
  iPhone's 115.
- **[measured]** The iPhone's rule "the smaller of the gain putting p99 at 680 cd/m² and the gain
  putting the median at L_median(E)" cannot be met by a global curve. On 10 of 30 clips the p99
  half bound and left the median 1–10 stops under its target. Those scenes span 4–5 scene stops
  from median to p99, and the iPhone shows 2.6 stops there.
- **[measured]** A shoulder that puts the camera's own white (HLG 100 % after the gain) on the
  display peak, with exposure set by the median alone, already brings most daylight clips to a
  2.7–3.1-stop span. The local Laplacian of `2026-12-01-local-contrast-for-hdr-video.md` closes
  the rest at β 0.6–0.95, and the median, p99 and p99.9 then sit on the iPhone's targets.
- **[measured]** E alone cannot tell a lamp-lit room from a night exterior below 100 lux; the
  clip's own on-screen span (p99 over median of the camera's rendering) can: about 2 stops in
  evenly lit rooms, 7–8 at night with point lights. A rule on it brings the two lamp-lit rooms
  from 1.5 cd/m² (round 2) to 33 and keeps the night exterior at 1.3.
- **[measured]** Still off target after round 3: p5 in high-contrast daylight (8–27 cd/m²
  against 2–5), because the exposure that lifts the median lifts the camera's flare-filled
  shadows; and interior chroma (ICtCp C 0.12–0.14 against the iPhone's 0.08–0.09).

## Reference set and method

- 30 Sony HLG clips (3840×2160, 4:2:2 10-bit HEVC, BT.2020 HLG), named by scene kind: night,
  underexposed, overexposed, high contrast, backlit, flat, portrait, lamp light, warm and cool
  light, muted and vivid colour, bright and pale, foliage, ordinary daylight. Four frames each,
  at 10, 35, 60 and 85 % of the clip.
- Frames are decoded with ffmpeg to full-range R′G′B′ (BT.2020 NCL, 4:2:2 chroma interpolated),
  rendered in NumPy and written as 10-bit HEIC through Core Image's
  `writeHEIF10Representation` in BT.2100 HLG. Every delivered file was read back: 10-bit, ICC
  profile "Rec. ITU-R BT.2100 HLG", HEIF `nclx` primaries 9 and transfer 18,
  `CGColorSpaceIsHLGBased`.
- Each version of a frame is a separate file with a small label, so Quick Look's arrow keys flip
  between them. The rounds' stills are kept with the reference set, outside the repository.
- Luminance statistics are taken on a 1000 cd/m² reference HLG display (BT.2100 EOTF, system
  gamma 1.2), as in `2026-12-01-iphone-hdr-video-rendering.md`. Faces: the largest Vision
  `VNDetectFaceRectanglesRequest` face, median of the inner half of its box. Chroma: ICtCp C by
  rendered-luminance band.
- Working space: scene-linear BT.2020, y = 3.74 · HLG⁻¹(signal), so HLG 38 % (BT.2408 18 % grey)
  is 0.18 and HLG 100 % is P = 3.74.
- **Recorded exposure.** The local clips are re-encoded cuts without the `rtmd` track. EV100 was
  read from 23 originals (`rtmd` FNumber, ExposureTime and ISO via ExifTool; EV100 =
  log2(N²/t) − log2(S/100)); the 24th came from the exposure-reader pass. The cuts do not start
  at the originals' first frame (a frame comparison at 0.8 s differed by 15–54 grey levels), so
  each clip's EV100 is the median over its whole original. Every original was a cloud-only
  placeholder: each was copied, read, the copy deleted, and the original evicted and confirmed
  dataless again.

## Round 1: the starting recipe, grey anchored

Three mid slopes, 1.2, 1.3 and 1.4; nothing else differs.

- **Tone, on luminance only.** Y = 0.2627R + 0.6780G + 0.0593B, and R, G, B × f(Y)/Y. With
  x = log2(Y/0.18): u = s·x up to a knee xk, then a quadratic shoulder
  u = s·xk + s(x − xk) − s(x − xk)²/(2(xe − xk)) that ends with zero slope exactly at HLG 100 %
  (xe = 4.377 stops over grey; xk = 2.87, 2.31, 1.83 for s = 1.2, 1.3, 1.4). A toe
  f = v²/(v + 0.004) after it; both anchors are solved so grey stays 0.18 and HLG 100 % stays P.
- **Chroma in Oklab**, lightness and hue held, then Y put back on the curve by an equal-RGB gain
  (Oklab hue and C/L are invariant to scaling, so that gain cannot move hue). C ×=
  k_shadow · k_vibrance · k_highlight: ×0.80 below −6 stops (smoothstep from −2.5); vibrance
  1 + 0.30 · midtone window · clamp(1 − (C/L)/0.30, 0, 1) · (1 − 0.70 · skin weight), skin a
  Gaussian on Oklab hue at 46° (σ 15°; skin measured at 43–49°); ×0.25 at the peak (smoothstep
  from +1.5 stops).
- **Gamut**: distance compression toward max(R, G, B) as in ACES's reference gamut compression
  (threshold 0.80, limit 1.20, power 1.2); any channel above P moved toward Y until it fits.

**[measured]** On an ordinary daylight frame: grey 26.0 cd/m² in every version; HLG 75 % white
202 (original) → 312 / 380 / 430; median 11.6 → 9.6 / 8.8 / 8.0; HLG 10 % 1.1 → 0.3 / 0.2 /
0.1. The curve adds contrast about a grey that the iPhone renders 2.1 stops brighter.

## Round 2: the iPhone's targets as a global rule

- **Exposure gain before the look**, per clip from its four frames: the smaller of (a) the gain
  putting p99 at 680 cd/m² and (b) the gain putting the median at
  log10 L = 0.05 + 2.02/(1 + exp(−4.02(log10 E − 1.23))), E = 2.5 · 2^EV100 lux (both from the
  iPhone note). Where the camera clipped more than 1 % of pixels, p99 is its clip level, so (a)
  does not apply.
- **Shoulder ends at the camera's white.** x = log2(G·y/0.18); above grey a soft clip
  u = s·x / (1 + (s·x/U′)ⁿ)^(1/n), slope s at grey, with U′ solved so the camera's HLG 100 % lands
  exactly on the display peak; super-whites sit on the peak. An asymptotic shoulder that only
  approached the peak left p99.9 near p99 and rendered clipped skies grey; n = 1 kept the most
  medians on target in a scan from 0.8 to 4. Toe 0.002.
- **Chroma**: round 1's shadow and highlight cuts replaced by the iPhone's measured envelope by
  rendered luminance (relative to 50–100 cd/m²): 0.72 at 0.25, 0.85 at 1, 0.83 at 3.2, 0.91 at
  7.1, 0.96 at 14, 1.0 at 32–71, 0.91 at 141, 0.76 at 283, 0.46 at 529, 0.21 at 837 cd/m², the
  bands' centres, linear in log10 L. Vibrance kept. No overall scale: faces already measured
  ICtCp C 0.089, the iPhone's value.

**[measured]** At slope 1.3, (a) bound on 10 clips and (b) on 20. A front-lit portrait (EV100
11.9, rule b): median 130, face 183, p99 636, face chroma 0.089. An ordinary daylight frame
(EV100 14.3, rule a): median 23, p99 699. A lamp-lit room (EV100 0.6, E ≈ 3.7 lux): the logistic
gives 1.5 cd/m², darker than the camera's own 3.3. A night exterior (EV100 −1.1): median 1.1,
p99 987. One clip named "night" read EV100 8.6 (f/4, 1/120 s, ISO 250): a bright scene.

## Round 3: local contrast, the median rule, a low-light rule

Slope 1.3; two local-contrast strengths, medium and strong.

- **Order**: scene-linear y → local contrast → exposure gain → the round-2 look. The local stage
  works on log luminance, so the gain commutes with it except through its two guards.
- **Local contrast** is a NumPy port of the POC's analysis (Halide `apps/local_laplacian`, MIT
  **[3rd]**, with the HDR remap and the compressed coarsest level), run on scene stops before
  the look:
  - guide: 4×4 means of log2 RGB and log2 Y at quarter resolution, clamped to
    [log2 0.18 − 12, + 6];
  - K = 16 levels 1.2 stops apart, J = 8 pyramid levels, r(d) = β·d + (1 − β)·σ·tanh(d/σ) with
    σ = 1/1.56 scene stops (the POC's 1 display stop through slope 1.3 and system gamma 1.2);
  - gain S·max(Δ, 0)·black guard + H·min(Δ, 0), the guard from −13 to −10 display stops on the
    region level; guided regression on log RGB (radius 2, ε = 0.105 scene stops²), coefficients
    sampled bilinearly at full resolution; the peak guard against the camera's white.
  - **[measured]** With K = 10 (2 stops apart, 3.1σ) fine texture kept half its amplitude; with
    K = 16, 84–99 %. On a synthetic 7-stop edge the gain steps within one pixel and each flat
    half's gain is uniform (+1.85 / −1.56 stops). 0.2 s per quarter-resolution frame in NumPy.
- **Exposure**: the gain puts the rendered median, after local contrast, on its target; the p99
  rule is dropped, and the shoulder holds the highlights.
- **Low-light rule** (below 100 lux; at and above, the iPhone's flat 117 cd/m²):
  - night weight w = smoothstep(3.5, 6.0, span₀), span₀ = log2(p99/median) of the camera's own
    rendering on screen;
  - a room is rendered as if lit at no less than 30 lux: the logistic gives 34 cd/m² there, inside
    the iPhone's lamp-lit bedrooms' 22–67 at 6–31 lux; a night exterior follows the logistic at E;
  - target = 10^((1 − w)·log10 L(max(E, 30)) + w·log10 L(E)), and never below the original
    rendering's median.
  - It uses only the clip's own statistics, reproduces both iPhone groups and cannot darken a dim
    clip. A floodlit night exterior with evenly spread light would read as a room.
- **Strength, per clip** (each search re-solves the gain):
  1. span target median → p99 on screen: strong 2.6 stops, medium halfway between the span
     without local contrast and 2.6; a night-like clip keeps its own span;
  2. β is the largest value meeting the span target with H = 1; a clip already within it gets
     H = 0 (no darkening);
  3. daylight and interiors: p5 under 2 cd/m² lowers β until p5 is 2 (strong) or halfway in log
     (medium); p5 over 5 where local contrast is active lowers the Shadows scale S, to −1 at
     most, until p5 is 5 or halfway.

**[measured]** One frame each, cd/m² (original / medium / strong; iPhone: p5 2–5, median 115,
face 95, p99 680, p99.9 850, clipping under 0.1 %, face C 0.089):

| Frame | p5 | Median | Face | p99 | p99.9 | Clipped % | Face C |
|---|---|---|---|---|---|---|---|
| Portrait, front-lit | 1.0 / 6.9 / 6.9 | 14 / 130 / 130 | 23 / 183 / 183 | 259 / 636 / 636 | 404 / 749 / 749 | 0 / 0.003 / 0.003 | 0.090 / 0.089 / 0.089 |
| Ordinary daylight | 2.2 / 17 / 16 | 11.5 / 110 / 109 | 12 / 113 / 113 | 529 / 769 / 726 | 894 / 903 / 847 | 0.08 / 0.03 / 0 | 0.033 / 0.043 / 0.043 |
| Lamp-lit room | 0.19 / 1.1 / 1.8 | 3.3 / 33 / 33 | 2.9 / 28 / 28 | 13 / 128 / 128 | 17 / 154 / 154 | 0 | 0.093 / 0.142 / 0.143 |
| Night exterior | 0.07 / 0.01 / 0.01 | 1.4 / 1.3 / 1.3 | — | 980 / 987 / 987 | 987 / 994 / 994 | 1.6 / 1.7 / 1.7 | — |
| High contrast | 0.76 / 31 / 23 | 3.8 / 137 / 134 | — | 994 / 847 / 731 | 1001 / 858 / 741 | 15.6 / 0 / 0 | — |
| Second lamp-lit room | 0.40 / 1.95 / 2.17 | 3.8 / 35.5 / 35.5 | — | 15 / 134 / 134 | 18 / 151 / 150 | 0 | — |

- **[measured]** Across the 30 clips at strong: high-contrast daylight spans land at 2.59–2.65
  stops with p99 636–735, β 0.59–0.95 and exposure +1.6 to +5.3 stops. Nine clips need nothing
  (span ≤ 2.6 and p5 ≥ 2, or night), so their medium and strong are identical.
- **[measured]** p5 stays above 5 in six high-contrast daylight clips even at S = −1 (8–27 cd/m²
  pooled over four frames). A clip whose darkest 5 % is true black is not lifted at all, as the
  black guard intends.
- **[measured]** Interiors gain chroma with exposure: a lamp-lit face from ICtCp C 0.093 to
  0.142, room midtones 0.12–0.14. The envelope multiplies the input's chroma, and ICtCp chroma
  grows with luminance.

## Limits

- One camera (Sony), 30 clips, four frames each; no other maker's HLG.
- Judged on SDR conversions of the HLG stills during the work; the owner judges on an HDR display.
- Six frames are tabulated; the per-clip plan's statistics come from quarter-resolution samples
  of the four frames pooled, so a single frame differs from them (one high-contrast frame: median
  137 against 117 planned).
- The low-light rule rests on two lamp-lit rooms and one night exterior.
- Stills only: no motion, so the local stage's temporal behaviour is the POC's measurement, not
  this one's.

## Open for the owner and the next rounds

- Which mid slope and which local-contrast strength, judged on the stills.
- p5 in high-contrast daylight: a lower floor in the look's toe, or a black point from the
  camera's flare level, would be the next things to try.
- Interior chroma: an envelope on absolute chroma rather than a multiplier.
- The paired iPhone-and-camera clips (open question 6) separate rendering from scene content,
  which every number here mixes.
