# A default look for neutral camera HLG: four rounds against the iPhone's targets

Date: 2026-11-30. Proof of concept for tracking issue #37, open question 2 of
`2026-11-30-hlg-video-rendering.md` ("the default look by eye"). Question: what does a look
need, on top of a fixed tone-and-colour recipe, to bring neutral camera HLG to the brightness,
contrast and colour an iPhone records? The owner judges the stills by eye; this note records
what each round rendered, why, and what it measured. It gives no opinion on which looks best.

Labels as in the HLG rendering note: **[measured]** run for this note on the development Mac
with a prototype kept outside the repository (NumPy on scene-linear BT.2020, a Swift tool writing
10-bit HLG HEIC); **[3rd]** third-party code. "Specification" at the end defines round 4 exactly.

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
- **[owner]** On round 3, strong local contrast is right, but every clip from 01 to 10 (night,
  underexposed, overexposed, high contrast, backlit) came out far too bright.
- **[measured]** The cause is the fixed median target. The camera or shooter metered those
  dark-key frames for the bright part (camera medians 1.4–7.5 cd/m²), and their EV100 says
  daylight, so the 117 cd/m² target lifted them +3.3 to +5.3 stops. Round 4 renders two exposure
  rules that keep a dark key:
  - a lift bounded to 1 stop over the camera's own exposure;
  - Krawczyk's key from the absolute scene luminance the recorded exposure gives.
  Under the bounded lift the dark-key medians are 6–54 cd/m², and faces in the backlit frames
  land at 84–120, around the iPhone's 95.

## Reference set and method

- 30 Sony HLG clips (3840×2160, 4:2:2 10-bit HEVC, BT.2020 HLG), named by scene kind: night,
  underexposed, overexposed, high contrast, backlit, flat, portrait, lamp light, warm and cool
  light, muted and vivid colour, bright and pale, foliage, ordinary daylight. Four frames each,
  at 10, 35, 60 and 85 % of the clip.
- Frames are decoded with ffmpeg to full-range R′G′B′ (BT.2020 NCL, 4:2:2 chroma interpolated),
  rendered in NumPy by the prototype, kept outside the repository, and written as 10-bit HEIC through Core Image's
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


### EV100 per clip

The EV100 that rounds 2–4 used (S5 and S6 read it).
- **rtmd clips.** For the 23 clips read from rtmd, EV100 is the median over every sample in the
  clip's whole original, computed per sample as log2(N²/t) − log2(S/100). rtmd carries one sample
  per frame: clip 13's 5.0 s original has 300. The range is the minimum and maximum over the same
  samples. The setting shown is the middle sample's (by sample time).
- **Clips without EV100: 06, 11, 18, 19, 25 and 26.** Round 2 read only clips whose camera
  rendering had a median under about 30 cd/m² in round 1; the camera median of each unread clip
  is shown. Without EV100, S5 treats a clip as daylight (median target 117.5, E_eff 2000 lux),
  and the scene key (S6) uses L̄ = 2000.

| Clip | Scene kind | EV100 | Range | Source |
|---|---|---|---|---|
| 01 | night | −1.10 | −1.44 … +1.56 | exposure-reader pass: the original's opening frame (f/1.4, 1/30 s, ISO 12800), not a median; that pass measured the median over all frames as −0.94 |
| 02 | night | 8.56 | 7.21 … 9.59 | rtmd, all samples of a 10.0 s original; middle sample f/4.0, 1/120 s, ISO 250 |
| 03 | underexposed | 0.88 | 0.56 … 4.45 | rtmd, all samples of 19.0 s; f/2.8, 1/30 s, ISO 16000 |
| 04 | underexposed | 6.56 | 4.61 … 7.56 | rtmd, all samples of 15.0 s; f/2.8, 1/120 s, ISO 1000 |
| 06 | overexposed | none | — | not read: camera median 304 cd/m² |
| 08 | high contrast | 13.46 | 11.23 … 14.48 | rtmd, all samples of 12.0 s; f/11, 1/146 s, ISO 125 |
| 09 | backlit | 9.21 | 8.21 … 10.23 | rtmd, all samples of 15.5 s; f/3.5, 1/120 s, ISO 250 |
| 10 | backlit | 10.23 | 8.92 … 11.23 | rtmd, all samples of 30.0 s; f/5.0, 1/60 s, ISO 125 |
| 11 | flat | none | — | not read: camera median 36.2 cd/m² |
| 12 | flat | 14.00 | 13.85 … 14.23 | rtmd, all samples of 15.0 s; f/11, 1/152 s, ISO 125 |
| 13 | portrait | 11.92 | 10.59 … 12.23 | rtmd, all samples of 5.0 s (300 samples); f/9.0, 1/60 s, ISO 125 |
| 14 | portrait | 8.21 | 7.21 … 9.21 | rtmd, all samples of 14.5 s; f/2.8, 1/60 s, ISO 160 |
| 15 | indoor lamp light | 0.56 | 0.56 … 3.88 | rtmd, all samples of 30.5 s; f/2.8, 1/30 s, ISO 16000 |
| 17 | warm light | 12.83 | 12.23 … 13.71 | rtmd, all samples of 20.0 s; f/11, 1/120 s, ISO 250 |
| 18 | warm light | none | — | not read: camera median 39.0 cd/m² |
| 19 | cool light | none | — | not read: camera median 58.3 cd/m² |
| 20 | cool light | 10.56 | 9.92 … 10.56 | rtmd, all samples of 13.0 s; f/5.0, 1/120 s, ISO 250 |
| 21 | muted colour | 13.58 | 13.15 … 14.08 | rtmd, all samples of 19.5 s; f/11, 1/173 s, ISO 125 |
| 22 | muted colour | 14.55 | 14.23 … 15.28 | rtmd, all samples of 14.0 s; f/11, 1/248 s, ISO 125 |
| 23 | vivid colour | 6.88 | 5.24 … 7.88 | rtmd, all samples of 39.5 s; f/2.8, 1/60 s, ISO 320 |
| 24 | vivid colour | 6.21 | 4.88 … 7.59 | rtmd, all samples of 30.5 s; f/1.4, 1/120 s, ISO 250 |
| 25 | bright, pale | none | — | not read: camera median 85.2 cd/m² |
| 26 | bright, pale | none | — | not read: camera median 45.4 cd/m² |
| 27 | green, foliage | 7.56 | 6.88 … 8.94 | rtmd, all samples of 11.5 s; f/2.8, 1/120 s, ISO 400 |
| 28 | green, foliage | 10.90 | 9.56 … 12.25 | rtmd, all samples of 19.0 s; f/6.3, 1/60 s, ISO 125 |
| 29 | ordinary daylight | 14.34 | 14.09 … 15.74 | rtmd, all samples of 50.0 s; f/11, 1/269 s, ISO 125 |
| 30 | ordinary daylight | 12.51 | 12.23 … 12.83 | rtmd, all samples of 15.5 s; f/11, 1/120 s, ISO 250 |
| 31 | overexposed | 12.51 | 11.53 … 13.51 | rtmd, all samples of 11.5 s; f/11, 1/120 s, ISO 250 |
| 32 | high contrast | 8.94 | 7.56 … 10.21 | rtmd, all samples of 32.5 s; f/3.2, 1/60 s, ISO 125 |
| 33 | indoor lamp light | 0.56 | 0.56 … 0.56 | rtmd, all samples of 7.0 s; f/2.8, 1/30 s, ISO 16000 |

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

## Round 4: exposure that keeps a dark key

Local contrast strong and look 1.3 throughout. All 30 clips, as `a original`, `b bounded lift`
and `c scene key`.

**[measured]** What round 3 did to clips 01–10, from the delivered stills (four frames pooled,
cd/m²; "above white" is the share above BT.2408 reference white, 203 cd/m²):

| Clip | EV100 | Exposure | Camera median / p99 / above white | Round 3 median / p99 / above white | Cause |
|---|---|---|---|---|---|
| Night | −1.1 | +0.91 | 1.4 / 313 / 1.3 % | 1.4 / 510 / 2.7 % | median held at the camera's; the look's contrast about it doubled the lights |
| "Night" (EV100 8.6) | 8.6 | +4.89 | 2.2 / 835 / 3.4 % | 117 / 712 / 29.1 % | daylight median target on a dark key |
| Underexposed | 0.9 | +2.40 | 2.0 / 42 / 0 % | 18.5 / 132 / 0 % | the low-light rule's room blend |
| Underexposed | 6.6 | +5.29 | 1.4 / 213 / 1.1 % | 110 / 682 / 26.1 % | median target |
| Overexposed | — | −1.57 | 304 / 392 / 72.4 % | 117 / 164 / 0 % | camera clipped; pulled down |
| High contrast | 13.5 | +4.57 | 2.9 / 988 / 15.1 % | 112 / 731 / 34.1 % | median target, backlit |
| Backlit | 9.2 | +4.40 | 3.1 / 987 / 4.7 % | 115 / 709 / 23.4 % | median target, backlit |
| Backlit | 10.2 | +3.33 | 7.5 / 994 / 22.4 % | 108 / 736 / 41.8 % | median target, backlit |

The rules, one job per stage:

1. **Exposure** places the midtones.
   - **Bounded lift.** G0 is the camera's own exposure at iPhone brightness, +1.16 stops: the
     gain that renders the camera's metered grey (0.18) at the iPhone's daylight log-average,
     80 cd/m². Δ is the correction the round-3 median target asks for. The gain is
     G0 · 2^(tanh Δ), so a lift is bounded to 1 stop over G0. A darkening is not bounded,
     because an overexposed camera clip has no bright key to protect.
   - **Scene key.** Krawczyk's key α = 1.03 − 2/(2 + log10(L̄ + 1)), with L̄ the log-average
     absolute scene luminance. The reflected-light meter equation (K = 12.5) puts the camera's
     metered grey at 0.125·2^EV100 cd/m². The rendered log-average is 127·α, so a daylight α of
     0.63 lands on the iPhone's 80.
2. **Strong local contrast, with its two halves set separately** (Highlights and Shadows in the
   local-contrast note).
   - The darkening half compresses bright regions until p99 meets the iPhone's p99 for the
     scene's light: the per-lux-bin median plus one frame-to-frame SD, 0.25 stops.
   - The lifting half brings p5 to 4.5–5.8 stops under the median, which is the iPhone's
     distance (2–5 cd/m² at 117).
   - Night-like clips keep their own highlights.
3. **Exposure is lowered** only if p99 is still over the cap at the strongest setting. It is never
   lowered below the camera's own p99, unless the camera clipped more than 1 % of pixels.

**[measured]** Dropped on the way:
- **Capping the gain by the iPhone's p75, p95 and p99 per-bin medians.** It pulled an ordinary
  daylight clip from 117 to 42 cd/m² and crushed a high-contrast one to 1.0. Capping the gain is
  the wrong lever where local contrast should compress, and a cap at the bin median flags half
  of the iPhone's own frames.
- **A symmetric bound.** It made the overexposed clip brighter than the camera.
- **One strength for both halves of local contrast.** Lifting p5 dragged a high-contrast clip's
  p99 from 633 to 318.
- **Faces as an exposure input.** Only some clips have one, so faces are measured instead.

**[measured]** Clips 01–10 after, from the delivered stills (median / p99 / above white;
face = the largest Vision face, inner half):

| Clip | Bounded lift | Face | Scene key | Face |
|---|---|---|---|---|
| Night | 0.4 / 368 / 1.5 % | — | 0.4 / 368 / 1.5 % | — |
| "Night" (EV100 8.6) | 11.3 / 834 / 10.4 % | 45 | 55.5 / 830 / 18.1 % | 137 |
| Underexposed (EV 0.9) | 9.3 / 234 / 1.7 % | — | 3.5 / 151 / 0.4 % | — |
| Underexposed (EV 6.6) | 5.9 / 540 / 7.3 % | — | 25.3 / 653 / 13.0 % | — |
| Overexposed | 116.5 / 164 / 0 % | — | 313.6 / 409 / 72.7 % | — |
| High contrast | 16.6 / 852 / 17.3 % | 120 | 72.2 / 858 / 26.5 % | 257 |
| Backlit (EV 9.2) | 16.8 / 852 / 8.3 % | 84 | 71.4 / 863 / 17.6 % | 192 |
| Backlit (EV 10.2) | 47.9 / 853 / 28.8 % | 110 | 55.9 / 858 / 30.4 % | 125 |

- **[measured]** Clips 11–33:
  - The bounded lift leaves nine of them within 0.1 stop of round 3.
  - It darkens the dark-key daylight clips by 0.2–1.7 stops, to medians of 30–100.
  - It takes the two lamp-lit rooms from a median of 33 to 17–18, five times the camera's.
  - Scene key darkens most of them a little, brightens three bright-key clips by 0.2–0.5 stops,
    and takes the lamp-lit rooms to 6.7–7.4.
- **[measured]** Both rules render the night exterior darker than the camera (median 0.4 against
  1.4) to keep its lights inside the iPhone's night p99 (3–10 lux bin plus one SD).
- **[measured]** p99 in clipped or bright high-contrast frames lands at 830–860, against round
  3's 710–740: the p99 goal is the bin median plus one SD.

## Specification: round 4 as rendered

Everything round 4 computed, defined exactly, so the stage can be built from this note alone.
Both exposure rules are specified; the owner has not chosen between them. Notation:
`clamp(x, a, b)`; `smoothstep(e0, e1, x) = t²(3 − 2t)` with `t = clamp((x − e0)/(e1 − e0), 0, 1)`;
`log2`, `log10`, `ln`; percentiles are linear-interpolated order statistics (NumPy's default).

### S1. Signals

- **Decode.** 10-bit limited-range Y′CbCr: `y = (Y − 64)/876`, `cb = (Cb − 512)/896`,
  `cr = (Cr − 512)/896`. 4:2:2 chroma is left-sited, and the odd columns take the mean of their
  two neighbours (the last column repeats). BT.2020 NCL:
  - `R′ = y + 1.4746·cr`
  - `B′ = y + 1.8814·cb`
  - `G′ = (y − 0.2627 R′ − 0.0593 B′)/0.6780`
- **HLG** (BT.2100). `a = 0.17883277`, `b = 1 − 4a`, `c = 0.5 − a·ln(4a)`.
  - `HLG⁻¹(e) = e²/3` for `|e| ≤ 0.5`, else `(exp((|e| − c)/a) + b)/12`, sign-mirrored below 0.
  - `OETF(E) = √(3E)` for `E ≤ 1/12`, else `a·ln(12E − b) + c`, with E clamped at ≥ 0.
- **Working space.** `rgb = 3.74 · HLG⁻¹(R′G′B′)` and `Y = 0.2627 R + 0.6780 G + 0.0593 B`. So
  HLG 38 % is 0.18, and the camera's white, HLG 100 %, is `P = 3.74`.
- **Display luminance** (1000 cd/m² reference HLG display): `nits(y) = 1000 · (max(y, 0)/3.74)^1.2`.
  The camera's own rendering of a pixel is `nits(Y)`.
- **The camera's clip test.** `clipped = share of samples with Y ≥ 3.74 · HLG⁻¹(0.99)`. The camera
  "clipped" when `clipped ≥ 0.01`.

### S2. Frames, samples and pooling

- **Frames.** Four per clip, at 10, 35, 60 and 85 % of the container duration.
- **Per frame, two quarter-resolution arrays** (960×540 for 3840×2160):
  - `Yp`: Y at every 4th pixel in each direction (rows and columns 0, 4, 8, …), for statistics;
  - `Lq`: the mean over each 4×4 block of `clamp(log2 Y, LMIN, LMAX)`, the local-contrast input (S4).
- **Pooling.** A clip's statistics (median, percentiles, log-average, clip share) are taken over
  the concatenation of its four frames' `Yp`. Each frame keeps its own `Lq`, analysed on its own;
  sample i of `Yp` takes the local gain at index i of that frame's quarter-resolution gain map.
- **The planning and rendering split.** Planning (S5–S8) renders luminance only:
  `L = nits(Curve_G(Yp · 2^g))`, with no guided upsample and no chroma. The rendered stills apply
  the planned per-clip parameters to every frame at full resolution through S3 and S4.

### S3. The look (mid slope s = 1.3)

**Tone curve `Curve_G(y)`**, for exposure gain G (y before the gain). Constants: `s = 1.3`,
`n = 1.0`, `t = 0.002`.

1. `inv_toe(v) = (v + √(v² + 4vt))/2`; `g0 = inv_toe(0.18)`; `U = log2(inv_toe(3.74)/g0)`.
2. `x = log2(max(G·y, 1e−12)/0.18)`; `xe = log2(G·3.74/0.18)`; `se = s·xe`;
   `U′ = se/((se/U)^n − 1)^(1/n)` if `se > U`, else `U′ = ∞`.
3. `sx = s·min(x, xe)`; `u = sx` if `sx ≤ 0`, else `u = sx/(1 + (sx/U′)^n)^(1/n)`.
4. `v = g0 · 2^u` (0 where `y ≤ 0`); `Curve_G(y) = v²/(v + t)`.

Grey stays 0.18 and the camera's white lands exactly on 3.74 for every G.

**Applying the look to an RGB pixel:**

1. `Yt = Curve_G(max(Y, 0))`; `rgb ← rgb · Yt/Y` (0 where `Y ≤ 1e−9`).
2. **Oklab.**
   - `lab = M2 · cbrt(M1 · M_2020→XYZ · rgb)`, with
     `M_2020→XYZ = [[0.636958, 0.144617, 0.168881], [0.262700, 0.677998, 0.059302], [0, 0.028073, 1.060985]]`
     and Oklab's own M1 and M2.
   - `C = √(a² + b²)`; `h = atan2(b, a)` in degrees; `sat = C/L` (0 where `L ≤ 1e−6`).
3. **Chroma factor.** `x_out = log2(max(Yt, 1e−12)/0.18)`. Then `k = envelope(nits(Yt)) · k_vib`:
   - `envelope(L)`: linear in `log10 L` through (cd/m², k): (0.25, 0.72), (1, 0.85), (3.16, 0.83),
     (7.07, 0.91), (14.1, 0.96), (31.6, 1.0), (70.7, 1.0), (141, 0.91), (283, 0.76), (529, 0.46),
     (837, 0.21); held flat outside.
   - **Midtone window** `w_mid = smoothstep(−5, −2, x_out) · (1 − smoothstep(1.5, 3.5, x_out))`.
   - `w_low = clamp(1 − sat/0.30, 0, 1)`.
   - `w_skin = exp(−½ (dh/15)²)`, with `dh = ((h − 46 + 180) mod 360) − 180`.
   - `k_vib = 1 + 0.30 · w_mid · w_low · (1 − 0.70 · w_skin)`.
4. `a ← k·a`, `b ← k·b`; back to RGB through the inverses; `rgb ← rgb · Yt/Y₂` (`Y₂` the new
   luminance; unchanged where `Y₂ ≤ 1e−9`).
5. **Gamut compression.** With `ach = max(R, G, B)` (skipped where `ach ≤ 1e−9`):
   - `d = (ach − c)/ach` per channel;
   - constants `thr = 0.80`, `lim = 1.20`, `p = 1.2`;
     `scl = (lim − thr)/(((1 − thr)/(lim − thr))^(−p) − 1)^(1/p)`;
   - `n = max((d − thr)/scl, 0)`; `d′ = thr + scl·n/(1 + n^p)^(1/p)` where `d > thr`, else `d`;
   - `c ← ach − d′·ach`; then `c ← max(c, 0)`.
6. **Above the peak.** With `Y₃` the luminance and `mx = max(R, G, B)`: where `mx > 3.74`,
   `c ← Y₃ + (c − Y₃)·clamp((3.74 − Y₃)/(mx − Y₃), 0, 1)`.
7. **Encode.** `OETF(rgb/3.74)`, clipped to [0, 1].

### S4. Local contrast (strong)

**Constants.**
- `σ = 1/1.56` scene stops (1.56 = slope 1.3 × system gamma 1.2).
- `K = 16` intensity levels, `J = 8` pyramid levels.
- `LMIN = log2 0.18 − 12`, `LMAX = log2 0.18 + 6`, `R = LMAX − LMIN = 18`.
- `remap(d, β) = β·d + (1 − β)·σ·tanh(d/σ)`.

**Pyramid operators** (Halide `apps/local_laplacian`), separable, edge-clamped:
- `down(x)[i] = (x[2i−1] + 3x[2i] + 3x[2i+1] + x[2i+2])/8`, to size `⌈n/2⌉`;
- `up(x)[o] = 0.25·x[⌊o/2⌋ − 1 + 2(o mod 2)] + 0.75·x[⌊o/2⌋]`, to the finer level's size.

**Analysis of a frame at strength β** (β = 1 means a zero gain):

1. `u = (clamp(Lq, LMIN, LMAX) − LMIN)/R`; levels `l_k = k/(K − 1)`, k = 0…15.
   `r_k = l_k + remap((u − l_k)·R, β)/R`.
2. Gaussian pyramids of every `r_k` and of `u`, levels 0…7 (level j+1 = `down` of level j).
3. `pick(stack, v)`: `f = v·(K − 1)`, `i = clamp(⌊f⌋, 0, K − 2)`; linear between `stack[i]` and
   `stack[i+1]` at `f − i`.
4. **Top.** `out = pick(r_k level 7, u₇)`; `m = mean(u₇)`;
   `out ← out − u₇ + m + remap((u₇ − m)·R, β)/R`.
5. **Collapse,** for j = 6…0: `out ← up(out) + pick(r_k level j − up(r_k level j+1), u_j)`.
6. `Δ = (out·R + LMIN) − clamp(Lq, LMIN, LMAX)`, in scene stops.
   `region = up³(u₃)·R + LMIN`: the input pyramid's level 3, upsampled to level 0.

**The gain, two halves at their own strengths:**

- Black guard: `guard = smoothstep(−13, −10, log2(nits(Curve_G(2^region))/1000))`.
- `g = S·max(Δ(β_lo), 0)·guard + H·min(Δ(β_hi), 0)`, with `H` ∈ {0, 1} and `S` ∈ [−1, 1].
- **Peak guard,** where `g > 0`: `g ← g·h/(g + h + 1e−6)`. In planning,
  `h = max(log2(3.74/Y), 0)`; at full resolution, `h = max(log2(3.74/max(R, G, B)), 0)`.

**Full resolution** (rendered stills only):

1. Guide `I` = the 4×4 block means of `clamp(log2 R, G, B, LMIN, LMAX)`.
2. Guided regression of the quarter-resolution `g` on `I`. Box radius 2 (5×5, edge-clamped),
   `ε = 1.3·10⁻³ · 14²/1.56² = 0.1047`:
   - `a = (Σ_I + εI₃)⁻¹ cov(I, g)`, `b = mean(g) − a·mean(I)`;
   - then a and b are box-averaged.
3. a and b are sampled bilinearly at the full-resolution pixel centres (edge-clamped).
   `g_full = a·clamp(log2 rgb, LMIN, LMAX) + b`, then the peak guard.
4. `rgb ← rgb · 2^g_full`, before the exposure gain; then S3 at gain G.

### S5. Scene class: illuminance, night weight, round 3's median target

From the camera's rendering `L0 = nits(Yp)`, pooled: `med0 = median(L0)`,
`span0 = log2(p99(L0)/med0)`. Then:

- **EV100 unknown:** `w = 0`, `target = L_med(10⁶) = 117.5`, `E_eff = 2000` lux.
- **Otherwise** `E = 2.5·2^EV100` lux:
  - if `E ≥ 100`: `w = 0`, `target = L_med(E)`, `E_eff = E`;
  - else:
    - `w = smoothstep(3.5, 6.0, span0)`;
    - `target = max(10^((1 − w)·log10 L_med(max(E, 30)) + w·log10 L_med(E)), med0)`;
    - `E_eff = 10^((1 − w)·log10 max(E, 30) + w·log10 E)`.
- `L_med(E) = 10^(0.05 + 2.02/(1 + exp(−4.02·(log10 E − 1.23))))` cd/m² (the iPhone note's fit).
- A clip is **night-like** when `w ≥ 0.5`.

### S6. Exposure (both rules)

**Root finding.** `solve(f, goal)` bisects log2 G on [−8, 10] with 24 halvings, for a function
f increasing in G, and returns `2^midpoint`.

**Δ, the correction round 3's median target asks for.** On the pooled `Yp`, through the curve
alone (no local contrast, no chroma):

- `G_med = solve(G ↦ median(nits(Curve_G(Yp))), target)`;
- `G0 = 2^1.164`, where `nits(Curve_G0(0.18)) = 80` cd/m²: the camera's metered grey rendered at
  the iPhone's daylight log-average;
- `Δ = log2(G_med/G0)`.

**Bounded lift (b):** `G = G0 · 2^tanh(Δ)` when `Δ > 0`, else `G = G_med`. The bound is 1 stop.

**Scene key (c):**
1. `L̄ = exp(mean(ln max(0.125·2^EV100·Yp/0.18, 10⁻⁶)))` cd/m², or 2000 when EV100 is unknown.
2. `α = 1.03 − 2/(2 + log10(L̄ + 1))`.
3. `G = solve(G ↦ exp(mean(ln max(nits(Curve_G(Yp)), 10⁻⁴))), 127·α)`.

`0.125·2^EV100` is the reflected-light meter equation with K = 12.5. 127 puts a daylight α of 0.63
on the iPhone's log-average of 80.

### S7. The p99 cap

- iPhone p99 per illuminance bin (the iPhone note's table), at each bin's geometric centre:

  | lux | 5.5 | 17.9 | 56.6 | 178 | 562 | 1778 | 5623 | 17783 | 63096 |
  |---|---|---|---|---|---|---|---|---|---|
  | p99, cd/m² | 293 | 611 | 636 | 642 | 666 | 735 | 708 | 731 | 702 |

  `p99_iPhone(E)` is linear in `log10 E` between these points and held flat outside.
- `cap = p99_iPhone(E_eff) · 2^0.25`. 0.25 is the iPhone's frame-to-frame SD of log2 p99 over
  50 lux.
- If the camera did not clip (S1): `cap ← max(cap, p99(L0))`, so highlights never fall below the
  camera's own.

### S8. Per-clip local-contrast fit, and lowering the exposure

- **Fixed inputs.** The exposure G (from S6) stays fixed throughout the fit.
- **Measuring a setting.** `stats(β_hi, β_lo, S, H)` renders the pooled luminance:
  `L = nits(Curve_G(Yp · 2^g))`, with g from S4.
- **Baseline.** `s1 = stats(1, 1, 1, 0)`, no local contrast. From it:
  - `p99_goal = cap` for a clip that is not night-like, `max(cap, p99(s1))` for a night-like one;
  - `p5_lo = median(s1)/2^5.8` and `p5_hi = median(s1)/2^4.5`.
- **`bisect(ok)`** starts at lo = 0.15 and hi = 1. Seven times: `m = round((lo + hi)/2, 4)`; if
  `ok(m)` then `lo = m`, else `hi = m`. It returns lo: the largest tested β that satisfies `ok`.

1. **Darkening half.** `H = 1` if `p99(s1) > p99_goal`, else `H = 0` and `β_hi = 1`. With H = 1:
   - `β_hi = 0.15` if `p99(stats(0.15, 1, 0, 1)) > p99_goal`;
   - else `β_hi = bisect(β ↦ p99(stats(β, 1, 0, 1)) ≤ p99_goal)`.
2. **Lifting half.** It starts at `β_lo = β_hi`, `S = 1`. It is fitted only for clips that are not
   night-like. With `q = p5(stats(β_hi, β_lo, 1, H))`:
   - if `q < p5_lo`:
     - `β_lo = 0.15` if `p5(stats(β_hi, 0.15, 1, H)) < p5_lo`;
     - else `β_lo = bisect(β ↦ p5(stats(β_hi, β, 1, H)) ≥ p5_lo)`, searched over [0.15, 1];
   - else if `q > p5_hi` and `β_lo < 1`:
     - `S = −1` if `p5(stats(β_hi, β_lo, −1, H)) > p5_hi`;
     - otherwise seven halvings on [−1, 1] (same rounding): `S = lo`, the largest tested S with
       `p5 ≤ p5_hi`.
3. **Lowering the exposure.** If `p99(stats(β_hi, β_lo, S, H)) > cap` at the fitted setting,
   `G ← solve(G ↦ p99(stats at G), cap)`, with the fitted β_hi, β_lo, S and H fixed. The test is
   against `cap`, not `p99_goal`, so a night-like clip is lowered to the cap. This is what took the
   night exterior from a median of 1.4 to 0.4.
4. **What the rendered stills receive.** G, β_hi, β_lo, S and H, applied to every frame (S2).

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

- Which exposure rule (round 4's bounded lift or scene key), and the look's mid slope; the
  owner chose strong local contrast after round 3.
- p5 in high-contrast daylight: a lower floor in the look's toe, or a black point from the
  camera's flare level, would be the next things to try.
- Interior chroma: an envelope on absolute chroma rather than a multiplier.
- The paired iPhone-and-camera clips (open question 6) separate rendering from scene content,
  which every number here mixes.
