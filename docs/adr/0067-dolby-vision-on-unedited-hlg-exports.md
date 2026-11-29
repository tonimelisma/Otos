# 0067. Dolby Vision on unedited HLG exports, by RPU injection into the original

- Status: accepted
- Date: 2026-11-29

## Context and problem

The owner decided (issue 7, 2026-11-28) that HDR (HLG) exports carry Dolby Vision 8.4
metadata, that Dolby Vision is an export feature and never added in playback, and that an
export keeps the source's format and metadata. An unedited video exports as its original's
bytes (APP-052), so adding Dolby Vision to one means changing a file Otos otherwise copies
whole, without losing anything a camera put in it. MED-005 states the behavior.

The proof of concept (on a camera's 4K 59.94 fps HEVC 10-bit 4:2:2 HLG clips, with an `rtmd`
timed-metadata track, `uuid` boxes and an XML `meta` box) established, on the macOS 27.2 SDK:
- Decoding the video through a video composition with `perFrameHDRDisplayMetadataPolicy =
  .generate` gives each frame a `DolbyVisionRPUData` attachment. It equals the RPU NAL unit
  (type 62) Apple's HEVC encoder writes for that frame, minus the unit's 2-byte header
  `7c 01`, and the encoder writes that unit last in the access unit.
- Appending each RPU to its original compressed sample and adding `dvvC` beside `hvcC` gives
  a file that is the original byte for byte plus the metadata. AVFoundation recognises Dolby
  Vision in it and decodes every frame, and the owner judged the result better than the plain
  HLG.
- `AVAssetWriter` cannot copy such a file completely: it drops the `rtmd` track, the `uuid`
  boxes, the XML `meta`, the exact edit list, and an added `dvvC`.
- Generating the metadata for 4K 59.94 fps runs at about 0.45× real time, so it is long work.

## Decision drivers

- An export keeps the source's format and metadata; only the metadata is added.
- Nothing is re-encoded: the picture is the camera's.
- A container the writer does not fully understand is never written wrongly.
- The level written is the one Dolby's table gives, not a copy of what one encoder chose.
- Long work has an owner, progress and a Cancel that leaves nothing behind.

## Considered options

### Box-level injection into the original (chosen)

Parse the movie's boxes, append one RPU NAL unit after each video sample, add `dvvC` to the
sample entry, and rewrite only what that moves: the video's `stsz`, `stsd`, every track's
`stco`/`co64`, and the sizes of `mdat`, `moov` and the boxes between.
- Good: every other byte is the original's: tracks AVFoundation does not copy, `uuid` boxes,
  XML metadata, edit lists, sample entries. No picture loss and no encode time.
- Bad: Otos owns a container writer, and must refuse what it does not understand.
- Failure modes: a structure the parser does not know is refused and the original exported,
  so the person gets a correct file without Dolby Vision, and the log says why.

### Re-encode through `AVAssetWriter`, which adds Dolby Vision by itself

- Good: no container code; Apple's encoder writes the RPUs and `dvvC`.
- Bad: a generation loss on every export and 0.6–0.8× real time for 4K60; the writer drops
  camera tracks and boxes, so the export is not the source's file.
- Failure modes: a "lossless" export that is visibly re-encoded and missing metadata.

### Passthrough copy through `AVAssetWriter` with RPUs added to each sample buffer

The proof of concept's first version.
- Good: no box parsing.
- Bad: the same losses as above (`rtmd`, `uuid`, `meta`, the edit list), and the writer
  dropped the added `dvvC`.
- Failure modes: a file that is neither the original nor complete.

### Write the box rewriter in Python or a third-party library (Bento4, MP4Box)

- Good: existing tools.
- Bad: a new runtime dependency (ADR 0001) for a few hundred lines of Swift; the later
  edited-video export needs the same writer as an owner in OtosKit.
- Failure modes: a bundled tool's behavior Otos cannot test or change.

## Decision

- **What gets Dolby Vision.** An export of a video that is unedited (its recipe neutral),
  keeps its location and is not exported as Original, whose one video track is HEVC with BT.2020 primaries and the
  HLG transfer function and carries no `dvcC`, `dvvC` or `dvwC` (AVFoundation's format
  description, the platform's decode facts). Original stays the file as it is on disk
  (ADR 0038); an edited or location-removed export goes through `MediaFileWriter` as before
  (passthrough for a trim alone, the edit's re-encode otherwise, ADR 0065), and its Dolby
  Vision comes with the edited-video export.
- **Where the metadata comes from.** One decode through `AVVideoComposition.Configuration`
  with `.generate`, BT.2020 HLG output and `sourceTrackIDForFrameTiming` set to the video
  track, so the composition emits one frame per sample. Frames arrive in presentation order;
  sample k by presentation time (decode time plus `ctts`) gets frame k. The match is checked
  twice: as many frames as samples, and each frame's offset from the first equal to its
  sample's within half the shortest frame. Either failing refuses.
- **What is written** (`DolbyVisionExport`, `MovieContainerWriter`): each sample gains
  `length · 7c 01 · RPU`, with the length field as wide as `hvcC`'s `lengthSizeMinusOne`
  says; the sample entry gains, right after its last child box, a 32-byte `dvvC` (a QuickTime
  sample description may end its children with a 4-byte zero terminator, and a box after it
  is never read): `DOVIDecoderConfigurationRecord` version
  1.0, profile 8, the level, `rpu_present_flag` 1, `el_present_flag` 0, `bl_present_flag` 1,
  `dv_bl_signal_compatibility_id` 4, the rest zero. A test checks this record against the one
  Apple's encoder writes for the same stream. Profile 8 uses `dvvC` (profiles up to 7 use
  `dvcC`), and Apple's 8.4 files keep the `hvc1` sample entry, which lets every HEVC decoder
  play the base layer as HLG.
- **The level rule.** The lowest level of Dolby's table whose maximum pixel rate covers
  width × height × the highest frame rate (from the shortest sample duration), whose maximum
  width covers the coded width, and whose maximum bitrate (the Main or High tier column, by
  the HEVC stream's tier in `hvcC`) covers the most bits any one second of the stream holds.
  The table, as Dolby Vision Profiles and Levels publishes it:

  | Level | Max pixel rate (pixels/s) | Max width | Example | Main tier (Mb/s) | High tier (Mb/s) |
  |---|---|---|---|---|---|
  | 01 | 22,118,400 | 1280 | 1280×720 @ 24 | 20 | 50 |
  | 02 | 27,648,000 | 1280 | 1280×720 @ 30 | 20 | 50 |
  | 03 | 49,766,400 | 1920 | 1920×1080 @ 24 | 20 | 70 |
  | 04 | 62,208,000 | 2560 | 1920×1080 @ 30 | 20 | 70 |
  | 05 | 124,416,000 | 3840 | 1920×1080 @ 60 | 20 | 70 |
  | 06 | 199,065,600 | 3840 | 3840×2160 @ 24 | 25 | 130 |
  | 07 | 248,832,000 | 3840 | 3840×2160 @ 30 | 25 | 130 |
  | 08 | 398,131,200 | 3840 | 3840×2160 @ 48 | 40 | 130 |
  | 09 | 497,664,000 | 3840 | 3840×2160 @ 60 | 40 | 130 |
  | 10 | 995,328,000 | 3840 | 3840×2160 @ 120 | 60 | 240 |
  | 11 | 995,328,000 | 7680 | 7680×4320 @ 30 | 60 | 240 |
  | 12 | 1,990,656,000 | 7680 | 7680×4320 @ 60 | 120 | 480 |
  | 13 | 3,981,312,000 | 7680 | 7680×4320 @ 120 | 240 | 800 |

  Dolby defines a level as the maximum pixel rate, decoded width and bitrate a decoder
  supports for a profile, so a stream signals the lowest level that holds all three. 4K at
  59.94 fps is 497,166,336 pixels/s: above level 8, within level 9. Apple's HEVC encoder
  writes level 7 for 4K 59.94 (the proof of concept's re-encode, and a 4K60 encode measured on
  generated frames for this ADR), which is below the stream's pixel rate; iPhone 4K60 Dolby
  Vision captures carry level 9. Otos follows the table. A stream beyond level 13 is refused.
- **Refusals** (`MovieContainerRefusal`, `DolbyVisionExport.Refusal`), each exporting the
  original unchanged with `op=export.dolbyVision phase=refused reason=…`: a fragmented movie
  (`moof` or `mvex`); more than one video track; a data reference to another file; compact
  sample sizes (`stz2`); several sample descriptions on the video track; a sample entry other
  than `hvc1`/`hev1`; file offsets the writer does not rewrite (`saio`, and an `iloc` item
  with construction method 0, located by file offset — a camera's `iloc` whose item lives in
  its `meta`'s own `idat`, method 1, moves with its box and is kept); samples outside
  `mdat`, overlapping, or (where a suffix goes) empty; an edit list with more than one media
  edit or a rate other than 1; frames that do not match the samples by count or timing, or a
  frame without metadata; an `hvcC` length field too short for an RPU; a 32-bit box size,
  sample size or chunk offset that would overflow (a writer that changed box forms would move
  further bytes, so the file is refused rather than reshaped).
- **Long work.** Generation runs on a dispatch queue of its own, set as the task's executor
  preference: AVFoundation's reader blocks its calling thread for each frame, and a pass on
  the cooperative pool would hold one of its few threads for minutes (on CI's three-core
  runner, parallel passes held all of them and starved the rest). It reports seconds decoded; the export bar shows `Adding Dolby
  Vision: 0:12 of 0:45` under its title and fills by them (DES-094). Each export request's
  work is a task the bar's Cancel cancels; generation stops at the next frame, the writer at
  its next 8 MB write, and the item's scratch folder goes with it (ADR 0038), so no partial
  file reaches the folder. The plan is computed in full before writing, so the free-space
  floor is checked against the file's exact size.
- **The rewriter is the container owner for exports.** `MovieContainer` reads the box tree
  and sample tables; `MovieContainerWriter` plans and streams a rewrite that adds bytes to
  one track's samples and boxes to its sample entry. The edited-video export will reuse the
  reader, the moov rebuild and the offset rewrite to put re-encoded samples into the source's
  own container. It lives in OtosKit, not in MediaMetadata: it is a writer for export, not a
  fact read from a file's bytes (ADR 0039), and the only codec facts it needs come from
  AVFoundation.

## Real-sample check

The branch's own `MovieContainer`, `MovieContainerWriter` and `DolbyVisionExport` sources were
run on three of a camera's 4K 59.94 fps HLG MP4s (15–22 s, 200–336 MB, with `rtmd`, `uuid`
and a top-level `meta`). The first run refused all three: their top-level `meta` holds an
`iloc`, which the reader first refused outright. Its one item (a lens profile) uses
construction method 1, so the rule became "refuse method 0 only", with a test on a
camera-shaped `meta`. After that, every video sample is the original plus one RPU, every
sound and `rtmd` sample and every other box is identical, the `meta` is byte for byte the
original's, the level is 9, and AVFoundation decodes every frame with its RPU. The run took
2.1–2.2× each clip's length. Generated tests found the QuickTime terminator the same way.

## Consequences

- An HLG camera clip exported as JPEG or HEIC (the formats that shape a file) arrives as its
  original plus Dolby Vision; as Original it is the file on disk.
- An export of a long HLG video takes about twice its length on 4K60; the bar says what it is
  doing and Cancel works throughout.
- Dolby's profile 8 is specified for 10-bit HEVC; a 4:2:2 camera clip gets the same metadata.
  The proof of concept showed AVFoundation recognising and decoding such files; other
  decoders may play only the HLG base layer.
- A container the rewriter refuses exports without Dolby Vision; the log names the structure,
  so the reader can grow to cover it with a test.

## Confirmation

MED-005 is validated by `OtosTests/DolbyVisionExportTests.swift` on generated media: the
box-by-box and sample-by-sample comparison, a movie box before the media, the unchanged
exports (SDR, Dolby Vision already, Original), the refusals (fragmented, two video tracks),
Cancel, the level table, the `dvvC` record against Apple's encoder, and the frame-to-sample
match. Review rule: a change to a movie's container outside `MovieContainerWriter`, or a
Dolby Vision level taken from an encoder's choice rather than the table, contradicts this ADR.

Sources: Dolby Vision Profiles and Levels (Dolby's level table, as reproduced in
[HDR Explained Part 4: Dolby Vision](https://h-m-entertainment.com/hdr-explained-part-4-dolby-vision/),
whose level 6 pixel rate reads 119,065,600, a misprint of 3840 × 2160 × 24 = 199,065,600,
and confirmed for 4K24 and 4K60 by
[Emby's Dolby Vision profiles and levels page](https://emby.media/learn/articles/video/hdr/formats/dolby-vision/profiles-and-compatibility/Dolby-Vision-Profiles-Levels.html));
Dolby Vision Streams Within the ISO Base Media File Format, as implemented by FFmpeg
([`libavformat/dovi_isom.c`](https://www.ffmpeg.org/doxygen/trunk/dovi__isom_8c_source.html))
and Chromium
([`media/formats/mp4/dolby_vision.h`](https://chromium.googlesource.com/chromium/src/media/+/refs/heads/main/formats/mp4/dolby_vision.h))
for the record layout and the `dvcC`/`dvvC` split; Apple,
[Incorporating HDR video with Dolby Vision into your apps](https://developer.apple.com/av-foundation/Incorporating-HDR-video-with-Dolby-Vision-into-your-apps.pdf)
(2021), for profile 8 with compatibility 4 as HLG-compatible 10-bit HEVC and for generating
metadata through `AVVideoComposition`. Dolby's own PDFs and support articles were not
reachable when this was written (404 or certificate errors), so the table is taken from
secondary reproductions that agree with each other and with the arithmetic.
`docs/research/2026-11-29-dolby-vision-rpu-injection.md` holds the measurements.

## Retirement proof

Retired only if the owner drops Dolby Vision from exports, or Apple's writer learns to keep a
source's container exactly; either needs MED-005 changed in a superseding ADR.

## Reversal plan

Remove the Dolby Vision branch from `MediaExporter.write`, `DolbyVisionExport`, the bar's
detail line and MED-005; unedited videos export as their bytes again. `MovieContainer` and
`MovieContainerWriter` stay if the edited-video export uses them. Files already exported
stay the person's.
