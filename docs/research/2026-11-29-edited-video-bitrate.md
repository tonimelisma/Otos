# Edited video: encoder format, Dolby Vision on re-encodes, and the bitrate rule

Date: 2026-11-29. macOS 27.2 SDK, an M1 Pro (8 cores, 16 GB) under heavy load from other
sessions (load average 60 to 300 during the runs). Serves ADR 0069 and MED-006.

## Questions

1. What does Apple's HEVC encoder write for an HLG re-encode at 4:2:0 and at 4:2:2, and does it
   write Dolby Vision for both?
2. What bitrate should an edited video be encoded at, instead of the export presets' defaults?
3. How fast is the encode?

## Samples

Read-only local copies of three kinds of camera footage, each described by its format:
- camera HLG: 3840×2160, 59.94 fps, HEVC Main 4:2:2 10 (Rext), about 97 Mbit/s, LPCM sound, an
  `rtmd` timed-metadata track, `uuid` boxes and an XML `meta` box;
- camera SDR: 2160×3840 (a portrait clip, rotated by its track matrix), 59.94 fps, HEVC 4:2:2
  10-bit BT.709, about 100 Mbit/s;
- phone HLG with Dolby Vision 8.4: 3840×2160, 60 fps, HEVC Main 10 4:2:0, about 52 Mbit/s, AAC
  and APAC sound and seven `mebx` timed-metadata tracks.

Each was decoded through an `AVVideoComposition` that keeps its colour (HLG BT.2020 or BT.709),
with `perFrameHDRDisplayMetadataPolicy = .generate` for HLG, and encoded by `AVAssetWriter`
(HEVC, `AVVideoAverageBitRateKey`, the source's profile), then compared with the source's own
decode by ffmpeg's `psnr` and `ssim` filters over the first 3 s (2 s for SDR).

## 1. What the encoder writes

| Output | `dvvC` | RPU NAL units (type 62) |
| --- | --- | --- |
| HLG, HEVC Main 10 4:2:0 | profile 8, level 9, compatibility 4 | one per frame (121 of 121) |
| HLG, HEVC Main 4:2:2 10 | none | none |

This proof of concept's composition (AVFoundation's own compositor) gave every frame a
`DolbyVisionRPUData` attachment in both cases (121 of 121), so the metadata exists; the encoder
only inserts it for 4:2:0. An export that turns the encoder's insertion off
(`kVTHDRMetadataInsertionMode_None`) and appends each frame's RPU to its encoded sample itself,
as `DolbyVisionExport` does for unedited clips (ADR 0067), gets Dolby Vision for both chroma
formats by one path, with Dolby's level table rather than the encoder's choice.

Otos's composition uses its own compositor (`VideoEditCompositor`), and for its frames
AVFoundation generated **no** metadata with the same policy: the first composed frame of a
generated HLG clip carried none. The export therefore takes the metadata from one decode of the
*encoded* video through AVFoundation's compositor, ADR 0067's pass, after the encode.

## Trims between frames

The composition draws a frame at its range's start even when no source frame starts there. A
camera clip (59.94 fps) trimmed at 2.0 s gave the encoder a first frame 1/600 s long before the
frame at 2.002 s: 481 frames for 8 s, a shortest frame that read as 600 fps, and Dolby Vision
refused as beyond every level. A phone clip's frames sit 1/600 s off the 60 fps grid (0, then
0.001667, 0.018333…), so the range is moved to the source's own frame start times, read from its
sample table, not to a grid.

## On the owner's clips, end to end

`MediaFileWriter.writeVideo` on local copies, load average 20 to 40:

| Clip | Edit | Result | Time |
| --- | --- | --- | --- |
| camera HLG, 21.5 s | Exposure +0.5, trim 2–10 s | 480 frames 4:2:2 HLG, 96.7 Mbit/s, Dolby Vision 8.4 level 9; LPCM and `rtmd` kept, every track 8.008 s | 14.4 s |
| camera HLG, 18 s | trim 3–9 s only | the original's samples from the sync sample before 3 s plus an RPU each, level 9; no re-encode | 2.6 s |
| camera SDR, 2.5 s portrait | Exposure +0.3, Saturation +0.3 | 2160×3840 4:2:2 BT.709, 96.7 Mbit/s, no Dolby Vision | 3.0 s |
| phone HLG, 27 s | Exposure +0.4, trim 4–14 s | 600 frames 4:2:0 HLG, 52.6 Mbit/s, Dolby Vision level 9; AAC, APAC and all seven `mebx` tracks kept | 15.4 s |

The re-encodes ran at 0.55× to 0.83× real time, the Dolby Vision pass included; the trim alone
at 2.3×.

## 2. Quality against bitrate

The ratio is the target over the source's own rate scaled by pixels (`crop` encodes the
top-left 1920×1080 quarter at a quarter of that rate).

| Source | Ratio | Mbit/s written | PSNR-Y (dB) | SSIM-Y |
| --- | --- | --- | --- | --- |
| camera HLG | 0.35 | 33.3 | 46.12 | 0.9862 |
| camera HLG | 0.5 | 47.7 | 46.87 | 0.9883 |
| camera HLG | 0.75 | 71.5 | 47.50 | 0.9899 |
| camera HLG | 1.0 | 95.6 | 47.92 | 0.9910 |
| camera HLG | 1.25 | 120.2 | 48.26 | 0.9920 |
| camera HLG, crop | 0.35 | 8.5 | 46.98 | 0.9851 |
| camera HLG, crop | 0.5 | 12.0 | 47.73 | 0.9870 |
| camera HLG, crop | 0.75 | 18.0 | 48.33 | 0.9886 |
| camera HLG, crop | 1.0 | 24.0 | 48.83 | 0.9899 |
| camera HLG, crop | 1.25 | 29.9 | 49.27 | 0.9910 |
| phone HLG | 0.35 | 19.2 | 43.38 | 0.9857 |
| phone HLG | 0.5 | 26.9 | 44.40 | 0.9881 |
| phone HLG | 0.75 | 39.3 | 45.56 | 0.9902 |
| phone HLG | 1.0 | 52.1 | 47.15 | 0.9926 |
| phone HLG | 1.25 | 65.5 | 48.56 | 0.9941 |

The camera SDR clip is left out: this proof of concept's composition did not time its frames by
the source track (`sourceTrackIDForFrameTiming`, which Otos's composition sets), and on that
portrait clip its frames drifted by one against the source's, so PSNR compared different frames
(26 dB, with single frames at 48.6 dB). Its encodes did run at the target rates (34 to 96 Mbit/s
for 35 to 100 Mbit/s targets).

Conclusions:
- **The rule is the source's rate scaled by pixels, at ratio 1.** At the source's own rate the
  re-encode keeps PSNR-Y near 48 dB and SSIM-Y above 0.99 for every source, which is visually
  transparent; the camera's curve has flattened there (going to 1.25× buys 0.3 dB), and halving
  the rate costs 1 to 3 dB. Ratio 1 also makes an edited export the size of the source's range,
  which is what "output matches the source" leads a person to expect.
- **Scaling by pixels is safe for crops.** A quarter-frame crop given a quarter of the rate came
  out 0.9 dB better than the whole frame at the same ratio, so a crop is never starved.
- The phone's curve is steeper: its source is already an efficient encode, so each generation
  costs more. A higher ratio for it would trade size for under 1.5 dB; the rule stays one ratio
  for every source.
- The encoder met its target closely: written rates were 1% under to 5% over the target
  (`VideoBitrate.overshoot` bounds the estimate at 10% over).

## 3. Encode speed

Real-time factors of the 4K HLG encodes (seconds of video per second of encoding, decode,
composition and encode together), with the load average at the time:
- camera HLG 4:2:2: 0.19× to 0.58× at load 61 to 103;
- the same, crops: 0.06× to 0.37× at load 152 to 279;
- phone HLG 4:2:0: 0.06× to 0.11× at load 234 to 306.

On an idle machine issue #7's measurement was 0.6× to 0.8×; under these loads the encode ran
3 to 10 times slower, which is the machine's condition, not the pipeline's (ADR 0057). A 45 s
4K60 clip therefore takes from about a minute idle to several under load, which is why the
status bar counts its seconds.

## Sources

- Apple, `VTCompressionProperties.h`: `kVTCompressionPropertyKey_HDRMetadataInsertionMode`.
- Apple, `AVVideoComposition.h`: `perFrameHDRDisplayMetadataPolicy`.
- `docs/research/2026-11-29-dolby-vision-rpu-injection.md`: the RPU attachment and the level
  table.
