# Rendering neutral camera HLG: the pipeline, the look, exposure and local contrast

Date: 2026-11-30. Research for video Auto on neutral camera HLG (tracking issue #37). Today's
Auto matches a clip's luminance histogram to iPhone video statistics. On the reference set (30
Sony HLG clips of different scene kinds) it lifted a night street to near daylight and left an
indoor room with a bright window too dark. This note asks: what does a finished-looking render
of neutral HLG consist of, where does each part sit in the pipeline, and what can be reused.

Labels: **[std]** a standard; **[maker]** a camera or software maker's own document; **[SDK]**
the macOS 27.2 SDK headers; **[paper]** peer-reviewed or arXiv;
**[3rd]** third-party posts, code or vendor pages; **[measured]** run on the development Mac for
this note; **[owner]** a decision by the owner, 2026-11-30.

## Decisions

- **[owner]** Video gets a rendering stage for neutral camera HLG: exposure, tone and colour,
  local contrast. iPhone and other phones' HDR are finished and skip it (Auto already makes no
  tone change to clips carrying Dolby Vision).
- **[owner]** The tone-and-colour rendering is tuned by eye on the reference clips first, then
  refined from paired iPhone and camera clips of the same scenes.
- **[owner]** The Edit pane's "Log:" line becomes one "Source:" line that names what stage 2
  decided (log encoding, neutral HLG, finished) with a menu to override it.
- **[owner]** The rendering is a selectable look, so other looks can be added later.
- **[owner]** ACES 2.0 is rejected (see below). Deliberate under-exposure is the shooter's
  choice, and manual lenses without recorded aperture are out of scope.
- **[owner]** RAW photos, camera HLG and log footage show with a look by default: everywhere they
  appear, the grid included, they look normal and processed before anyone presses Auto. It is a
  setting that can be turned off for the whole library in Settings, and for one item in the Edit
  pane.
  Open: which parts the default includes (the look alone, or also per-clip exposure and local
  contrast); whether they are stored as slider values or computed as a default the sliders sit
  on; RAW photos' default look; what an unedited export writes; and the thumbnail rebuild for
  existing libraries.

## The pipeline

| # | Stage | Applies to | Control |
|---|---|---|---|
| 1 | Decode, read the colour tags | everything | automatic |
| 2 | Source conversion to neutral HLG | log, PQ | Source line |
| 3a | Exposure per clip | neutral camera HLG | Auto sets Exposure |
| 3b | Tone and colour (the look) | neutral camera HLG | Source line's look; below the sliders |
| 3c | Local contrast | neutral camera HLG | Auto sets Highlights and Shadows |
| 4 | The owner's edits | everything | sliders, crop, rotate, trim |
| 5 | Output: screen, HLG + Dolby Vision, SDR | everything | automatic |

Per source: camera log runs 2 (shipped, ADR 0066) and 3; camera HLG (Sony HLG and HLG1–3, other
makers' BT.2100 HLG) runs 3; iPhone and other phone HDR skip 3; SDR video stays SDR, where Auto
is Apple's `autoAdjustmentFilters` fitted into the sliders (shipped, `docs/research/2026-11-29-auto.md`).

**[maker]** Sony's HLG1, HLG2 and HLG3 "all apply a gamma curve with the same characteristics"
and differ in where they clip (about 87, 95 and 100% output) and in noise reduction
([Sony help guide](https://helpguide.sony.net/ilc/2320/v1/en/contents/0412D_picture_profile.html)).
One rendering therefore serves all three; HLG1 simply has less highlight data.

## What a finished render consists of

Nobody publishes the iPhone's video rendering. Apple documents the format only: HLG with Dolby
Vision Profile 8.4 metadata per frame ([Apple](https://developer.apple.com/news/?id=rwbholxw)).
Commercial HLG LUT packs convert HLG to SDR and do not claim a phone look
([xtremestuff](https://xtremestuff.net/hlg-normalized-updates-iphone-hdr-support/)). Apple's only
published conversion is Apple Log to Rec.709 SDR, and Apple told a developer asking for an HLG
version to file a request ([Apple forums](https://developer.apple.com/forums/thread/853370)).
What research does say about the parts:

**A tone curve on brightness only.**
- **[std]** ACES 2.0 applies its curve to a lightness correlate J only, so hue is untouched, and
  then compresses chroma and gamut
  ([ACES overview](https://docs.acescentral.com/system-components/output-transforms/technical-details/rendering-overview/)).
- **[std]** Its curve is an S with a toe and a shoulder, and its contrast through mid-grey is
  capped at a log-log slope of 1.55
  ([ACES tone mapping](https://docs.acescentral.com/system-components/output-transforms/technical-details/tone-mapping/)).
- Per-channel RGB curves shift hue and saturation, so a recipe uses a gain on brightness
  applied equally to R, G and B.

**Colour that depends on brightness.**
- **[paper]** A pixel-wise study of a professional SDR and HDR master
  ([ASC StEM2, arXiv 2604.06276](https://arxiv.org/html/2604.06276v1)) found mean chroma change
  −0.039 below 20 cd/m², +0.003 at 20–100 and −0.008 above 100. Hue moved 2.38° on average
  (P95 6.52°, ICtCp). One global monotonic curve explained luminance with mean R² 0.9986. 95.4%
  of the residual was in self-luminous highlights, which are 18.3% of pixels.
- **[paper]** Lighter colours look more colourful (the Hunt effect), so compressing luminance
  needs a matching chroma correction ([arXiv 1711.08925](https://arxiv.org/pdf/1711.08925v1.pdf)).
- **[3rd]** Scaling chroma by both intensity and existing saturation keeps hue
  ([patent US10542296](https://image-ppubs.uspto.gov/dirsearch-public/print/downloadPdf/10542296)).
  This is what a Vibrance control does, and a flat Saturation does not.

**Brightness and contrast that viewers prefer.**
- **[paper]** Viewers maximised contrast and chose brighter than conventional displays; brightness
  preference followed room light, and contrast preference did not
  ([Rempel 2009](https://www.cl.cam.ac.uk/~rkm38/pdfs/rempel09vvp.pdf)).
- **[paper]** High saturation helps only to a point
  ([sectional tone mapping](https://www.researchgate.net/publication/309149375_HDR_for_legacy_displays_using_sectional_tone_mapping)).
- **[std]** BT.2408 places a white card at 75% HLG (203 cd/m²) and 18% grey at 38%
  ([BT.2408](https://www.itu.int/dms_pub/itu-r/opb/rep/R-REP-BT.2408-7-2023-PDF-E.pdf)).

**Night stays night.**
- **[paper]** Night Sight keeps the darkest regions near black and sets its shadow gain from
  scene illuminance: 2.2^(1 − clamp((log E − log 0.1 lux)/(log 200 − log 0.1), 0, 1)). Below
  5 lux it adds vignetting and up to 20% saturation ([arXiv 1910.11336](https://arxiv.org/pdf/1910.11336.pdf)).
- **[paper]** Krawczyk's key value is α(Ȳ) = 1.03 − 2/(2 + log10(Ȳ + 1)), with Ȳ the log-average
  scene luminance in cd/m² ([thesis](https://people.mpi-inf.mpg.de/alumni/d4/2014/krawczyk/phd/krawczyk07phd_final.pdf)).
  Through his curve, mid-grey renders about 3.3 stops darker than daylight at EV100 −1, 1.5 at
  EV100 3, 0.6 at EV100 6 and 0.3 at EV100 9. The constants are empirical.

**Local contrast.**
- **[3rd]** An Apple staff engineer said the iPhone camera's global tone mapping is off by
  default and "local tone mapping is used to constantly adjust the tone curves"
  ([Apple forums](https://developer.apple.com/forums/thread/130735)). The reply does not say
  whether that covers video.

### A starting recipe for the default look (to be tuned by eye)

In scene-linear BT.2020 after exposure, with 18% grey at 0.18:
1. Luminance Y; a gain g(Y)/Y applied to R, G and B. g is an S-curve in log space around grey
   (mid slope about 1.2–1.4) with a toe that keeps black near black and a shoulder that reaches
   the HLG peak smoothly instead of clipping.
2. Chroma scaled by a function of Y and of existing chroma: slightly down in deep shadows, up in
   midtones for low-chroma colours (vibrance, with skin hues protected), down toward the path to
   white in highlights. Hue held in a hue-linear space (ICtCp or Oklab).
3. Out-of-gamut colours compressed toward the gamut, not clipped.
4. Encoded back to HLG.

The parameters are taste. The measurements below replace taste with data where possible.

## Exposure from the camera's own record

- **[std]** Sony XAVC writes exposure per frame in its `rtmd` timed-metadata track, in SMPTE
  RDD 18 local sets ([RDD 18](https://pub.smpte.org/doc/rdd18/20120314-pub/rdd18-2012.pdf)):
  - `0x8000` iris F-number, `0x8103` ND, `0x8109` shutter time, `0x810A` master gain in
    0.01 dB, `0x810B` ISO.
- **[std]** GoPro's GPMF records `SHUT`, `ISOE` and `WBAL` per frame
  ([gpmf-parser](https://github.com/gopro/gpmf-parser), MIT or Apache-2.0).
- **[3rd]** Canon, Nikon, Fujifilm, Panasonic and DJI record exposure in reverse-engineered
  atoms, mostly per clip ([ExifTool tag tables](https://exiftool.org/TagNames/)). ExifTool's
  licence keeps its code out of Otos.
- **[SDK]** The macOS 27.2 SDK adds RDD 18-derived QuickTime keys (`CameraISOSensitivity`,
  `CameraShutterSpeedTime`, `CameraLensIrisFNumber`).
- **[measured]** A reference-set Sony a6700 night clip opens at f/1.4, 1/30 s, ISO 12800 and
  +40 dB gain: EV100 = log2(N²/t) − log2(S/100) ≈ −1.1, a dark scene. Its auto exposure then
  moves: across its 3,240 frames ISO runs 8000–16000 and the shutter 1/30–1/60 s, so per-frame
  EV100 runs −1.44 to +1.56 in about 1/3-stop steps. The median lands on a neighbouring step
  for different frame sets (all frames −0.94; 64 spread evenly −0.76; 32 −0.94; 512 −1.12), and
  the mean is −0.80 at every count. Measured with MediaMetadata's reader (0.9.12) and an
  independent decode of every frame.
- **[measured]** Three reference-set Sony daylight clips record f/2.8 and a 180° shutter at
  59.94 fps (RDD 18 gives the angle priority over the 1/120 s time), EV100 6.2–7.6.
- **[measured]** Reference-set iPhone HDR clips record `SceneIlluminance` per frame (Core
  Media's milli-lux data type: thousandths of a lux, a UInt32), plus the track-level
  `CameraLensIrisFNumber` (F1.80 or F1.48). Medians over 64 frames of three clips: 116, 403
  and 545 lux. They record no ISO or shutter, so no EV100.
- Scene luminance from EV100 is L = 2^(EV100 − 3) cd/m² with the reflected-meter constant
  K = 12.5 ([Exposure value](https://en.wikipedia.org/wiki/Exposure_value)).

Because iPhone clips record scene illuminance per frame, how bright the iPhone renders a scene
against how bright it was can be measured across a library's iPhone clips. That gives an
exposure target for camera clips without relying on anecdote.

## Local contrast

- **[measured]** The MIT-licensed [hdr-plus](https://github.com/timothybrooks/hdr-plus) finish
  stage is grey-only exposure fusion. Its `combine()` uses two layers without downsampling,
  which is a 7×7 Gaussian, about 4 px of locality. It is built to compress into 8-bit SDR, so
  it is not a regional tone mapper for HDR output and is not reused.
- **[measured]** Core Image's `CIHighlightShadowAdjust` is one blur scale plus a per-pixel
  function. On linear values above 1.0, `highlightAmount` 0.5 turned 2.0 into 3.49: it expands
  HDR highlights. This is issue #17's mechanism. `CIToneMapHeadroom` and `CISystemToneMap`
  are global, and no local tone-map filter exists on macOS 27 outside `CIRAWFilter`.
- **[3rd]** Halide's [local_laplacian](https://github.com/halide/Halide/blob/main/apps/local_laplacian/local_laplacian_generator.cpp)
  app (MIT) is the halo-resistant multi-scale method. Run at quarter resolution with a guided
  upsample of the gain (`MPSImageGuidedFilter`), it costs an estimated 1–2 ms per 4K frame. That
  estimate is from per-kernel GPU timings on an M1 Pro (a 4K luma Gaussian plus Laplacian
  pyramid build in 0.89 ms); the whole pipeline was not timed.
- **[paper]** Temporally coherent local tone mapping exists, but both known methods are patented:
  Aydin et al. 2014 ([US9378543](https://patents.google.com/patent/US9378543)) and Eilertsen et
  al. 2015 ([US11107204](https://patents.google.com/patent/US11107204B2/en)). Otos smooths the
  low-resolution gain map over time, resetting at scene cuts.
- **[3rd]** HDRNet (Apache-2.0, [repo](https://github.com/google/hdrnet)) learns global and local
  affine colour transforms from before and after pairs on a bilateral grid. It is the candidate
  for learning a look from paired clips.

## ACES 2.0: rejected

**[measured]** Fed from HLG with 18% grey at ACES 0.18, the stock 1000-nit HLG output put grey at
14.4 cd/m², white at 106 and the clip's peak at about 340–400, against the original's 26, 203
and 1000. ACES reaches its peak only about 11.5 stops over grey; camera HLG carries about 4.4.
Re-anchoring it (r_hit 3.74, g 1.2, c_t 0.05696) restored the levels, but left a neutral,
deliberately flat rendering ([ACES Central](https://community.acescentral.com/t/aces-2-0-seeing-a-few-issues/5812)).
That rendering also shifted reds toward salmon and broke up near suns and neon. The owner
rejected it as the opposite of a finished look.

## How other applications present this

- **[3rd]** DaVinci Resolve Color Management takes each clip's input colour space from camera raw
  or embedded tags, falls back to a project default, and allows a per-clip override; tone
  mapping sits in input and output DRTs set per project
  ([Resolve manual](https://www.steakunderwater.com/VFXPedia/__man/Resolve18-6/DaVinciResolve18_Manual_files/part286.htm),
  [Frame.io](https://blog.frame.io/2023/12/04/color-management-cheat-sheet-davinci-resolve/)).
  Its Auto Color needs a colour chart, and Shot Match matches one clip to another
  ([Larry Jordan](https://larryjordan.com/articles/how-to-color-match-clips-in-davinci-resolve-20/)).
- **[maker]** Final Cut Pro applies a Color Conform effect to every imported clip, with a choice
  of conversion. HDR Tools converts between HLG and SDR, and log footage takes a camera LUT
  ([Apple](https://support.apple.com/guide/final-cut-pro/ver808063493/mac)).
- **[maker]** Lightroom desktop has applied Auto, profiles and presets to video since 6.3
  (April 2023). Profiles are a starting point that leaves the sliders untouched, and video has
  no Detail, Optics or Geometry ([Adobe](https://helpx.adobe.com/lightroom/desktop/edit-videos/edit-videos.html)).
- **[3rd]** Premiere Pro works natively in Rec.2100 HLG; users report that HLG needs much
  Lumetri work without an input LUT
  ([Adobe community](https://community.adobe.com/t5/premiere-pro-beta-discussions/discuss-rec-2100-hlg-hdr-workflow/m-p/11136852)).

No application found here renders neutral camera HLG to a finished look automatically. The
closest pattern to Otos's Source line plus look is Resolve's per-clip input space and Lightroom's
profile, which sits under the sliders.

## Open questions and proofs of concept

1. **The iPhone's brightness by scene illuminance.** Measure a library's iPhone HDR clips:
   `SceneIlluminance` against rendered luminance percentiles, face luminance (Vision), and
   chroma by luminance. The result is the exposure target and a data-based starting point for
   the look.
   Measured in `docs/research/2026-12-01-iphone-hdr-video-rendering.md`: the iPhone pins p99 at
   about 680 cd/m² and, above about 100 lux, the median at about 115 and faces at about 95.
2. **The default look by eye.** Implement the starting recipe outside Otos, render the reference
   set as before-and-after stills, and tune with the owner in rounds.
   Four rounds in `docs/research/2026-11-30-default-look-for-camera-hlg.md`: local contrast plus
   the camera's white on the peak meets the iPhone's p99 and p99.9; a fixed median target makes
   dark-key frames far too bright, so round 4 bounds the lift over the camera's own exposure.
3. **The exposure reader.** RDD 18 `rtmd` in MediaMetadata, then GPMF and the QuickTime keys.
   Check every reference-set clip reads, and that the night and window clips land where the
   owner wants.
4. **Local contrast cost and stability.** A Metal port of the local Laplacian at quarter
   resolution: 4K60 HLG playback cost with the rest of the edit, halos on moving edges, flicker,
   and shadow noise.
5. **Other makers' HLG.** No non-Sony HLG clip is in the reference set. The claim that one
   rendering serves every maker's neutral HLG is unverified until one is tested.
6. **Paired clips.** The same scenes filmed on an iPhone and a camera, to fit the look (3D LUT or
   HDRNet-style grid) and to test whether one rendering serves every scene.
