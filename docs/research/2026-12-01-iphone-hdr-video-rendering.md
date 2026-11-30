# How iPhone HDR video renders scenes of different brightness

Date: 2026-12-01. Proof of concept for tracking issue #37, open question 1 of
`docs/research/2026-11-30-hlg-video-rendering.md`. Apple publishes nothing about how the iPhone
renders video, but every iPhone HDR clip records the scene's illuminance per frame. Measuring a
library's clips against that record gives the exposure target and a data-based starting point for
the default look of neutral camera HLG, instead of anecdote.

Labels as in the parent note: **[SDK]** the macOS 27.2 SDK headers; **[3rd]** third-party code;
**[measured]** run on the development Mac for this note, with scratch tools outside the
repository.

## Findings

1. **The iPhone pins the highlights, not the midtones.** Across every scene from 50 to 180,000 lux,
   the 99th percentile of rendered luminance sits at about 680 cd/m² (HLG 0.94) and the 99.9th at
   about 850 (HLG 0.975). Frame to frame they vary by 0.25 stops (standard deviation of log2). The
   median varies by 0.8 stops and faces by 0.9. Almost nothing clips: the median frame has 0.01%
   of pixels at Y′ > 0.99.
2. **Above about 100 lux, scene brightness does not change the picture.** From an indoor room to
   full sun (three decades of illuminance), the median stays near 115 cd/m² (HLG 0.65, 0.8 stops
   under reference white) and faces near 95 (HLG 0.63, 1.1 stops under). A linear fit of p99
   against log10 lux has slope 0.03 decades per decade, and faces −0.05.
3. **Night stays night, but the scene decides how dark.** Below about 100 lux the median falls
   along a logistic curve whose half-way point is about 17 lux (fit below). At 4–20 lux, night
   exteriors lit by decorations rendered a median of 1–4 cd/m² while their p99 stayed at
   200–830. Lamp-lit bedrooms at 6–31 lux still rendered medians of 22–67, with faces at 7–41.
   The iPhone keeps the lights where they belong and lets the rest fall, rather than lifting the
   median to a target.
4. **Faces sit half a stop under the frame median.** The median offset is −0.5 stops (IQR −1.3 to
   +0.5). Face chroma is steady: ICtCp C 0.089 (IQR 0.075–0.100).
5. **Chroma peaks at 20–100 cd/m² and rolls off toward white.** Relative to the 50–100 cd/m²
   band, mean chroma is 0.91 at 100–200, 0.76 at 200–400, 0.46 at 400–700 and 0.21 at 700–1000.
   In shadows it is 0.83–0.91 at 0.5–10 cd/m². Indoor scenes keep more chroma (0.08–0.09 in the
   midtones) than daylight scenes (about 0.05), consistent with warm indoor light being kept
   partly warm. Scene content is confounded with rendering here; see the limits below.
6. **Shadows open, not crushed; noise level flat.** In scenes of 100 lux and more, p5 renders at
   1.8–4.7 cd/m² and p1 at 0.2–0.8 (median/p5 ≈ 4.9 stops). Shadow noise in the flattest dark
   blocks stays about 2 ten-bit codes from 4 lux to 1000 lux. The iPhone's noise reduction holds
   night shadows as clean as indoor ones.
7. **Newer iPhones render interiors brighter, faces the same.** At 100–1000 lux the iPhone 18 Pro's
   median was 154 cd/m² against the iPhone 15 Pro's 107 (+0.5 stops); faces were 97 and 98.

## Targets for a camera-HLG renderer

These are what the measurements support for stage 3 of the parent note's pipeline (exposure, the
default look, local contrast). They are targets for the default look's tuning rounds, not a
finished design.

- **Highlights (the look's shoulder and the exposure's upper bound):** p99 at 680 cd/m² (HLG
  0.94), p99.9 at 850 (HLG 0.975), clipping under 0.1% of pixels. Holding this constant for every
  scene, night included, is the most iPhone-like thing a renderer can do.
- **Midtones above about 100 lux (EV100 ≥ 5.3):** the median at about 115 cd/m² (IQR 76–166) and a
  face at about 95 (IQR 74–149), whatever the scene illuminance.
- **Below about 100 lux, cap the median by scene illuminance:**

  log10 L_median = 0.05 + 2.02 / (1 + exp(−4.02 · (log10 E − 1.23)))

  E in lux, L in cd/m²; RMS error 0.25 decades over 731 frames. It gives 118 cd/m² at 1000 lux
  and above, 97 at 100 lux, 64 at 50, 34 at 30, 12 at 17, 4.3 at 10 and 1.2 at 1 lux. A simpler hinge fits nearly as well (RMS
  0.25): flat at 117 cd/m² above 96 lux, and below that falling 1.33 decades per decade of lux.
- **A rule that reproduces findings 1–3:** choose the clip's gain as the smaller of (a) the gain
  that puts the clip's p99 at 680 cd/m² through the look and (b) the gain that puts its median at
  L_median(E). Daylight and interiors then land at the midtone target. A night street keeps its
  lights near 680 and its median near the fitted night level. This is a proposal from the data,
  to be tested in the default-look and exposure-reader proofs of concept.
- **Camera exposure to illuminance:** E ≈ 2.5 · 2^EV100 lux (incident-meter calibration C = 250;
  EV100 = log2(N²/t) − log2(S/100)). The parent note's Sony night clip at EV100 −1.1 gives
  E ≈ 1.2 lux and a median cap of about 1.2 cd/m². That the iPhone's `SceneIlluminance` equals an
  incident reading of the same scene is an assumption until the paired-clips proof of concept
  checks it.
- **Chroma envelope (multiplier on the look's chroma by rendered luminance, relative to
  50–100 cd/m²):** 0.85 at 0.5–2, 0.83 at 2–5, 0.91 at 5–10, 0.96 at 10–20, 1.0 at 20–100, 0.91 at
  100–200, 0.76 at 200–400, 0.46 at 400–700, 0.21 at 700–1000. Skin about C 0.09.
- **Shadows:** keep p5 near 2–5 cd/m² in daylight and interiors. Do not lift night shadows: at
  4–10 lux the iPhone's p5 was 0.04 cd/m².

## Tables

Each row is the median over the frames in that illuminance bin; luminance in cd/m² on a
1000 cd/m² HLG display. Faces: the largest face per frame, with the frame count in brackets.

| lux | frames | clips | p1 | p5 | p25 | median | p75 | p95 | p99 | p99.9 | log-avg | face |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 3–10 | 9 | 3 | 0.004 | 0.040 | 0.42 | 1.9 | 9.2 | 85 | 293 | 889 | 1.9 | — |
| 10–32 | 19 | 7 | 0.041 | 0.92 | 11.6 | 36 | 106 | 366 | 611 | 863 | 29 | 29 (11) |
| 32–100 | 31 | 8 | 0.37 | 1.0 | 15.4 | 64 | 145 | 386 | 636 | 710 | 39 | 83 (16) |
| 100–316 | 150 | 43 | 0.29 | 2.8 | 32.5 | 111 | 239 | 472 | 642 | 750 | 71 | 129 (103) |
| 316–1000 | 274 | 66 | 0.78 | 4.7 | 61.5 | 165 | 299 | 523 | 666 | 825 | 114 | 92 (173) |
| 1000–3162 | 112 | 29 | 0.34 | 2.5 | 27.2 | 92 | 193 | 500 | 735 | 886 | 63 | 87 (46) |
| 3162–10000 | 40 | 12 | 0.52 | 4.0 | 34.9 | 100 | 194 | 491 | 708 | 873 | 77 | 71 (12) |
| 10000–31623 | 23 | 8 | 0.28 | 2.3 | 17.0 | 58 | 165 | 458 | 731 | 958 | 48 | 128 (4) |
| 31623–125893 | 56 | 15 | 0.17 | 1.8 | 23.0 | 109 | 264 | 497 | 702 | 896 | 61 | 85 (14) |

How much each statistic varies from frame to frame (standard deviation of log2, in stops). The
smaller the number, the more the iPhone holds that statistic constant:

| scenes | p5 | p25 | median | log-avg | mean | p75 | p95 | p99 | p99.9 | face |
|---|---|---|---|---|---|---|---|---|---|---|
| 50 lux and over (694 frames) | 1.82 | 1.20 | 0.80 | 0.77 | 0.44 | 0.53 | 0.32 | **0.25** | **0.24** | 0.89 |
| under 50 lux (37 frames) | 3.30 | 2.93 | 2.36 | 2.16 | 1.04 | 1.74 | 0.96 | 0.59 | **0.40** | 1.16 |

Scene illuminance itself varied by 3.0 stops (standard deviation) across these frames.

Spreads within a frame (median over frames, in stops): p75/p25 2.7; median/p5 4.9; p99/median
2.6; p99.9/median 2.9. Below 10 lux p99/median widens to 7.6 stops: lights stay bright while the
scene goes dark.

Fits against log10 lux over all 731 frames (RMS error in decades):

| statistic | fit | RMS |
|---|---|---|
| median | logistic above | 0.25 |
| median | log-linear: 1.76 + 0.085·log10 E | 0.34 |
| log-average | hinge: flat 80 cd/m² above 96 lux, slope 1.21 below | 0.24 |
| face | hinge: flat 100 cd/m² above 72 lux, slope 0.85 below | 0.27 |
| p95 | 2.54 + 0.044·log10 E | 0.13 |
| p99 | 2.73 + 0.031·log10 E | 0.08 |
| p99.9 | 2.82 + 0.028·log10 E | 0.07 |

Chroma (ICtCp C) by rendered-luminance band; the mean over each band's pixels, then the median
over frames:

| cd/m² | all (731 frames) | under 50 lux | 50–1000 lux | over 1000 lux | p90, all | relative to 50–100 |
|---|---|---|---|---|---|---|
| 0–0.5 | 0.052 | 0.050 | 0.053 | 0.052 | 0.089 | 0.72 |
| 0.5–2 | 0.062 | 0.070 | 0.066 | 0.056 | 0.108 | 0.85 |
| 2–5 | 0.061 | 0.075 | 0.068 | 0.053 | 0.111 | 0.83 |
| 5–10 | 0.066 | 0.082 | 0.075 | 0.051 | 0.127 | 0.91 |
| 10–20 | 0.070 | 0.080 | 0.082 | 0.051 | 0.139 | 0.96 |
| 20–50 | 0.075 | 0.078 | 0.087 | 0.052 | 0.145 | 1.02 |
| 50–100 | 0.073 | 0.082 | 0.084 | 0.049 | 0.131 | 1.00 |
| 100–200 | 0.066 | 0.079 | 0.076 | 0.050 | 0.118 | 0.91 |
| 200–400 | 0.055 | 0.067 | 0.056 | 0.051 | 0.097 | 0.76 |
| 400–700 | 0.034 | 0.052 | 0.031 | 0.040 | 0.062 | 0.46 |
| 700–1000 | 0.015 | 0.017 | 0.013 | 0.017 | 0.025 | 0.21 |

Shadow noise: the 10th percentile, over 8×8 blocks, of the ten-bit luma code standard deviation.

| lux | dark blocks (0.3–5 cd/m²) | mid blocks (20–100 cd/m²) |
|---|---|---|
| 3–10 | 2.1 | 3.9 |
| 10–32 | 1.9 | 2.3 |
| 32–100 | 2.2 | 3.0 |
| 100–316 | 2.1 | 2.7 |
| 316–1000 | 2.4 | 2.7 |
| 1000–3162 | 3.6 | 6.2 |
| 3162–10000 | 4.1 | 5.6 |
| 10000–31623 | 6.8 | 20.5 |
| 31623–125893 | 3.0 | 9.9 |

Above 1000 lux the flattest blocks are still textured (foliage, gravel), so those rows measure
texture rather than noise.

HLG signal for a neutral at these levels (BT.2100, 1000 cd/m²): 1 cd/m² 0.097; 2 0.130;
30 0.402; 65 0.550; 100 0.630; 115 0.654; 203 0.750; 600 0.922; 680 0.941; 850 0.975.

## Method

- **Library.** A library's camera roll held 185 iPhone clips from three months (September to
  November 2026); nothing older was there, so the 12 months asked for were not available. The 150
  smallest clips of at least 2 s were measured: 148 HDR clips from an iPhone 15 Pro (59) and an
  iPhone 18 Pro (89), and two SDR (BT.709) clips, from an older iPhone and the iPhone 15 Pro,
  left out.
  They were recorded in daylight, indoors and at night. Clips were chosen by the camera model a
  catalog had already read, so no file was opened to choose. Every clip was a cloud-only
  placeholder. Each was copied out (an APFS clone after download), evicted again at once with
  `FileManager.evictUbiquitousItem` and confirmed dataless, read from the copy, and the copy
  deleted. All 153 originals touched, including three read while choosing, were confirmed
  dataless at the end.
- **Scene illuminance.** `mdta/com.apple.quicktime.scene-illuminance` in the timed metadata track,
  one sample per frame. **[SDK]** `CMMetadata.h` defines it as "Scene illuminance measured in units
  of Lux". Its data type `kCMMetadataDataType_QuickTimeMetadataMilliLux` is "1/1000 of a Lux. An
  unsigned value between 0 - 100,000,000", a UInt32. **[3rd]** ExifTool unpacks the same
  big-endian UInt32 and notes it as milli-lux. **[measured]** Every clip's items carried data
  type `com.apple.quicktime.milli-lux`. Values here are divided by 1000 to give lux, and each
  sampled frame takes the sample nearest its presentation time.
- **Frames.** Five per clip, at the centres of five equal parts of the clip. AVAssetReader decoded
  them to the native 10-bit 4:2:0 (`x420`, MSB-aligned: codes up to 60800 = 950 << 6), and every
  second pixel in each direction was used.
- **Rendered luminance.** The HLG base layer as a BT.2100 reference display shows it at
  1000 cd/m²: video-range Y′CbCr, then BT.2020 non-constant-luminance R′G′B′, then the HLG inverse
  OETF to scene light, then the OOTF F_D = 1000 · Y_S^0.2 · E (system gamma 1.2, black 0).
  Displayed luminance is 1000 · Y_S^1.2; HLG 0.75 gives 203 cd/m². All 148 HDR clips carry Dolby
  Vision Profile 8.4. Its metadata, which maps this picture to other displays, is not applied:
  the HLG picture is what a camera-HLG renderer produces.
- **Percentiles** come from a histogram of log10 luminance in 0.0025-decade bins. Nine frames from
  two clips with the lens covered (p99 under 1 cd/m², illuminance about 0) were dropped, leaving
  731 frames from 147 clips. Illuminance ran from 3.6 to 181,000 lux; quartiles 290, 450 and
  1550 lux.
- **Faces.** Vision `VNDetectFaceRectanglesRequest` on the upright half-resolution luma,
  confidence ≥ 0.6, at least 40 px wide. The face's value is the median luminance of the inner
  half of the box (cheeks, nose, forehead); per frame the largest face counts. Faces were found
  in 382 frames from 108 clips.
- **Chroma.** ICtCp (BT.2100) from display-linear BT.2020 light: C = √(Ct² + Cp²). Per
  rendered-luminance band, the band's mean, median and 90th percentile; bands under 0.5% of a
  frame are left out.
- **Noise.** The standard deviation of ten-bit luma codes in 8×8 full-resolution blocks. Per
  frame, the 10th percentile over blocks whose mean renders at 0.3–5 cd/m² (dark) or 20–100
  (mid), needing at least 200 such blocks. The 10th percentile picks the flattest blocks, so it
  estimates noise rather than texture.

## Limits

- **Scene content and rendering are confounded.** Without the scene's own light, chroma by band
  mixes what the iPhone does with what scenes contain (bright things are often white), and the
  median depends on reflectance (a close-up of a white wall rendered 330 cd/m²). The
  paired-clips proof of concept separates them.
- **Night is thin.** 37 frames from 9 clips under 50 lux, and none under 3.6 lux once covered
  lenses are dropped. The night half of the logistic rests on few scenes.
- **Two models, three months.** One library and two iPhone generations, with the newer one about
  half a stop brighter indoors. Another library or a later iPhone may differ.
- **Short clips first.** Choosing the smallest clips favours short clips. Within a clip, five
  frames see the clip's exposure changes but not every one.
- **The display model is the reference HLG display**, not what an iPhone screen shows. The iPhone
  Photos app also applies the Dolby Vision metadata and its own display tone mapping. The HLG
  picture is the one Otos's renderer produces, so it is the right comparison.
- Every iPhone 18 Pro clip (89 of 148) carries Cinematic Video metadata tracks, so their effect
  cannot be told apart from the model's. AVAssetReader decodes the picture without
  applying them, so they were measured as ordinary video.
