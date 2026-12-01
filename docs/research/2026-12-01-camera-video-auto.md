# Camera video Auto: the sliders against the camera look (2026-12-01)

How close Auto's slider values draw the camera look the owner judged in rounds 1–5
(`2026-11-30-default-look-for-camera-hlg.md`, S1–S8), what the slider chain needed to get there,
and what a reading costs (ADR 0076, APP-110, APP-111).

## Method

- Ten clips of the reference set of 30 camera HLG clips (3840 × 2160, 4:2:2 10-bit HEVC, BT.2020
  HLG): 1 (night), 3 (underexposed), 8 (high contrast), 9 and 10 (backlit), 13 (portrait), 15
  (lamp-lit room), 20 (cool light), 25 (bright, pale), 31 (overexposed). The local clips are
  re-encoded cuts without the camera's timed metadata, so a temporary harness (not committed)
  handed camera Auto's own reading (`CameraAuto.read(frames:ev100:base:)`) each clip's EV100
  from the note's table in place of the track's; clip 25 has none and takes the bounded lift.
- Frames: the four camera Auto reads (10, 35, 60 and 85 %), through the clip's composition.
- ΔE_ITP (BT.2124) between the sliders' render (`ImageRenderer.applying` with Auto's recipe) and
  the plan's render through the look (`CameraAutoTarget.applied`), each frame at 960 px, mean
  over its pixels, then over the four frames. Luminance on a 1000 cd/m² HLG display (Core Image's
  linear × 203, clipped at the peak).
- An Apple M1 Pro (8 cores, 16 GB), the test build (`-Onone` Swift; Metal and Accelerate
  optimized whatever the build).

## The plans

The plans match round 5's (`Default look round 5` in the owner's reference folder): scene key
for every clip with EV100, the bounded lift for clip 25; clip 1's gain 1.883 (+0.91 stops,
median 1.4 cd/m², the camera's 1.43); clip 8's darkening half at β 0.495 (p99 615); clip 15's
gain 3.449 (median 13.8).

## Three slider chains

| Clip | main's chain | + Contrast curve, HDR Exposure shoulder | + Highlights and Shadows first |
| --- | --- | --- | --- |
| 1 | 17.37 | 3.93 | 3.93 |
| 3 | 13.53 | 5.62 | 5.62 |
| 8 | 20.80 | 10.70 | 4.71 |
| 9 | 15.95 | 5.69 | 5.86 |
| 10 | 18.96 | 6.54 | 2.59 |
| 13 | 14.30 | 4.67 | 4.67 |
| 15 | 10.69 | 3.76 | 3.76 |
| 20 | 8.96 | 2.88 | 2.88 |
| 25 | 12.36 | 1.84 | 1.84 |
| 31 | 10.60 | 6.30 | 2.73 |

Mean ΔE_ITP per clip over four frames.

- **main's chain** (Exposure = log2 G, Contrast `CIColorControls`): the fit drove Black Point to
  100 on eight clips and Vibrance to −66…+100 to imitate the slope at grey, and still missed by
  9–21. Contrast is a line through linear 0.5 (issue #15), which crushes every tone under it
  before it can steepen grey. Exposure pushed 4–20 % of clips 8, 9 and 10's pixels past the HLG
  peak, where the look's shoulder kept every one under it: p99 1000 against the look's 600–860.
- **Contrast as a slope about grey, HDR Exposure with the look's shoulder** (`LuminanceCurve`),
  and Exposure in display stops (1.2 · log2 G, Core Image decoding HLG through the OOTF; a probe
  of Core Image's decode: HLG 0.38 → 0.129, 0.75 → 1.00, 1.0 → 4.93, which is display light):
  medians within 3 % of the look's, nothing past the peak, Contrast fitted at 53–93. The
  high-contrast clips' highlights sat low (clip 8 p99 265–515 against 496–614): Highlights
  darkened, after the curve, regions the curve's shoulder had already compressed.
- **Highlights and Shadows first**, on the picture's own light, as the look's local contrast acts
  before its curve: clip 8 10.70 → 4.71, clip 10 6.54 → 2.59, clip 31 6.30 → 2.73; p99 within
  0.15 stops of the look's except clips 8 and 9, whose Exposure clamps at the slider's +4 (the
  plans ask 4.54 and 4.38).

Two Möbius shoulders in a row (Exposure's, then Contrast's) are one Möbius shoulder with the same
slope at grey and the same white, so the chain's tone curve is the look's: what remains is the
toe, the chroma envelope (the sliders' Vibrance and Saturation are global) and the local contrast's
grid and domain, which differ from the look's (K = 8 levels and a 14-stop domain against 16 and
18).

## The final values

| Clip | Exposure | Contrast | Highlights | Shadows | Brightness | Black Point | Vibrance | Saturation | ΔE_ITP |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | +1.10 | 62 | 0 | 0 | 10 | 55 | 0 | −12 | 3.93 |
| 3 | +1.88 | 75 | 0 | 0 | −1 | 0 | −7 | −12 | 5.62 |
| 8 | +4.00 | 92 | −84 | −3 | 20 | 0 | 15 | 3 | 4.71 |
| 9 | +4.00 | 80 | −22 | 22 | 15 | 0 | 14 | 4 | 5.86 |
| 10 | +2.78 | 64 | −68 | −3 | 0 | 0 | 12 | −5 | 2.59 |
| 13 | +3.00 | 63 | 0 | 0 | 4 | 24 | 17 | −10 | 4.67 |
| 15 | +2.14 | 69 | 0 | 0 | 0 | 2 | 89 | −1 | 3.76 |
| 20 | +2.92 | 65 | 0 | 0 | 0 | 0 | 7 | 7 | 2.88 |
| 25 | +0.13 | 61 | 0 | 0 | 3 | 23 | 12 | −8 | 1.84 |
| 31 | +1.34 | 53 | −72 | −72 | 15 | 100 | 12 | −12 | 2.73 |

## Cost per clip

Reading four 4K frames 0.09–0.56 s, the plan 0.90–1.84 s (four frames' samples and 12–20
statistics passes; 0–16 local contrast analyses), the slider fit 0.44–1.30 s on the 512 × 288
mosaic: 1.8–3.7 s per clip.

## In the background, at the reference size

Generated media only: six 3840 × 2160 HLG 4:2:2 clips of 60 frames (`GeneratedVideoClip`),
enriched one after another through `MediaEnricher.live`, the coordinator's path, scope
`.rendering`, Apply Auto off then on, twice each.

| Apply Auto | Per clip (ms) | CPU per wall second | Footprint after |
| --- | --- | --- | --- |
| off | 4–354 (an unedited clip's poster is QuickLook's) | 0.13, 0.76 | 126, 592 MB |
| on | 2,773–3,383, median 2,910 | 0.85, 0.87 | 593, 519 MB |

Peak footprint 1.1 GB in both, no growth from the first pass to the second. With Apply Auto on,
an unedited camera clip costs about 2.9 s: camera Auto's reading and the poster drawn through the
composition with its values.

- **[estimate]** The reference library's shape (`ReferenceShapedCatalog`) holds 2,247 videos Otos
  renders itself (its folder libraries, cameras and volumes; an Immich account's show the
  server's images). The catalog does not say which are camera HDR or log, so the bound is all
  of them: about 1 h 50 min of background work at 2.9 s each; SDR and phone clips read only
  their track (milliseconds) and draw no poster.
- **[estimate]** v89 takes back every untouched Auto recipe, so every RAW Auto applied is read
  again: about 6,500 on the reference shape, 2 h 10 min to 4.5 h at ADR 0075's 1.2–2.5 s each.

- **[measured]** v89 on a generated catalog of the reference library's shape (2.35 GB;
  `OTOS_SCALE_TEST=1 script/check.sh --only CatalogMigrationCostTests`): 1,501 ms at launch,
  24.8 KB of write-ahead log, the file's size unchanged. Both statements scan `media_asset` once.

## 4K playback with Auto's sliders

240 frames of a generated 3840 × 2160 59.94 fps HLG clip through
`AVAssetReaderVideoCompositionOutput` (decode, compose, 10-bit 4:2:0 out), two runs each:

| Composition | ms per frame | Frames per second |
| --- | --- | --- |
| Exposure +1 (HDR: the luminance curve) | 5.75–6.17 | 162–174 |
| A camera Auto recipe (Exposure +4, Contrast 92, Highlights −84, Shadows −3, Brightness 20, Vibrance 15, Saturation 3) | 9.55–10.03 | 100–105 |

Playback at 59.94 fps has 16.7 ms a frame.

## Conclusions

- Camera Auto's sliders draw the look within 1.8–5.9 ΔE_ITP per clip on these ten, with medians
  within 3 % and nothing past the peak.
- The chain needed Contrast about grey (issue #15), HDR Exposure that keeps the white on the
  peak with gamut compression there, and Highlights and Shadows before the tone controls.
- Exposure's ±4 is the remaining limit on the brightest-asked clips.
- A camera clip costs about 2.9 s once in the background; a 4K frame with Auto's sliders 10 ms.
