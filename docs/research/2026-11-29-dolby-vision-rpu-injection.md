# Dolby Vision 8.4 by RPU injection, and the level rule

Date: 2026-11-29. macOS 27.2 SDK, Apple silicon. Serves ADR 0065 and MED-005.

## Questions

1. Can Dolby Vision 8.4 be added to an HLG HEVC file without re-encoding, keeping every other
   byte of the camera's container?
2. Which Dolby Vision level should `dvvC` carry?
3. How does a test tell that AVFoundation recognises the result?

## Proof of concept (issue 7)

On a camera's HLG clips (4K 59.94 fps, HEVC 10-bit 4:2:2 in MP4, with an `rtmd` timed-metadata
track, `uuid` boxes and an XML `meta` box):
- Decoding through an `AVVideoComposition` with `perFrameHDRDisplayMetadataPolicy = .generate`
  gives each frame a `DolbyVisionRPUData` attachment, equal to the RPU NAL unit Apple's encoder
  writes for that frame minus its 2-byte header `7c 01`; the encoder writes it last in the
  access unit.
- Appending `length · 7c 01 · RPU` to each original sample, rewriting `stsz`, every `stco`
  and the `mdat` size, and adding `dvvC` beside `hvcC` gave a file byte-identical to the
  original but for those changes. AVFoundation recognised Dolby Vision and decoded every
  frame; the owner judged it better (brighter, as intended) than the plain HLG.
- `AVAssetWriter` passthrough dropped the `rtmd` track, `uuid` boxes, XML `meta`, the exact
  edit list and an added `dvvC`.
- Generating the metadata ran at about 0.45× real time for 4K 59.94 (about 2.2× the clip's
  length); a full Core Image re-encode at 0.6–0.8×.

## Measurements for this increment (generated frames, `AVAssetWriter` HEVC Main 10 HLG)

- With default settings, `AVAssetWriter` already writes `dvvC` and an RPU per frame for HLG
  output (`kVTHDRMetadataInsertionMode_Auto`). A plain HLG test clip needs
  `kVTCompressionPropertyKey_HDRMetadataInsertionMode = kVTHDRMetadataInsertionMode_None`.
- Apple's `dvvC` record, 24 bytes:
  - 320×180 at 30 fps: `01 00 10 0d 40 00…00` — version 1.0, profile 8, level 1, RPU and base
    layer present, no enhancement layer, compatibility 4.
  - 3840×2160 at 60 fps: `01 00 10 3d 40 00…00` — the same with **level 7**. The `hvcC` of that
    encode signals HEVC level 5.1 (`general_level_idc` 153).
- A generated 4K frame's RPU attachment was 420 bytes (12 of 12 frames carried one).
- Decoding with `AVAssetReaderTrackOutput` (10-bit 4:2:0 output): a file with `dvvC` and RPUs
  gives every decoded frame a `DolbyVisionRPUData` attachment (12 of 12); the same picture
  without them gives none (0 of 12). The tests use this, with the format description's
  `dvvC`, as "AVFoundation recognises Dolby Vision".
- `sourceTrackIDForFrameTiming` set to the video track made the composition emit exactly one
  frame per sample (12 frames for 12 samples).

## This increment's code on real clips

Three of a camera's HLG MP4s (4K 59.94 fps, 15–22 s, 200–336 MB; `rtmd`, `uuid`, top-level
`meta`), run through the branch's `MovieContainer`, `MovieContainerWriter` and
`DolbyVisionExport` (unchanged sources in a scratch harness), read-only on local copies:
- First run: all three refused, `reason=unrewrittenOffsets(iloc)`. The top-level `meta`
  (`hdlr` `nrtm`, `iinf`, `iloc`, `idat`, `xml `) has an `iloc` version 1 with one item, a
  lens profile, at construction method 1 (offset 0, length 7903, inside the `meta`'s own
  `idat`). Method 1 moves with its box, so only method 0 is refused now.
- Second run: `written`, level 9 for each. The proof of concept's checker found every video
  sample the original plus one RPU (1290, 870, 1170), every sound and `rtmd` sample identical,
  and only `mdat`, `moov`, the video `trak` chain, `stsd`, `stsz` and the three `stco` changed.
  AVFoundation read `dvvC` profile 8 level 9 compatibility 4 and decoded every frame with an
  RPU attached; the originals decode with none.
- Elapsed: 31 s for 14.5 s of video and 42 s for 19.5 s (about 2.1–2.2×); 79 s for 21.5 s
  while the machine ran at a load average near 300.
- Three iPhone Dolby Vision captures carry `dvvC` profile 8, level 9, compatibility 4 at
  3840×2160, and the export leaves them as they are (`alreadyDolbyVision`).
- A generated QuickTime movie's `hvc1` entry ends `hvcC`, `colr`, then four zero bytes; a
  `dvvC` appended after them was not read by AVFoundation, so `dvvC` goes after the last child
  box instead.

## The level rule

Dolby defines a level by its maximum pixel rate, maximum decoded width and maximum bitrate
(Main and High tier). The table (ADR 0065) puts 3840×2160 at 60 fps at level 9
(497,664,000 pixels/s); 59.94 fps is 497,166,336, above level 8's 398,131,200. Apple's encoder
writes 7 for 4K60, while iPhone 4K60 captures carry 9. Otos takes the lowest level whose
pixel rate, width and bitrate (by the HEVC tier) all cover the stream, and refuses beyond 13.

Dolby's own PDFs and support articles were unreachable from the research tools (404s and a
certificate error); the table comes from secondary reproductions that agree with each other
and with width × height × fps, except one reproduction's level 6 rate (119,065,600, a misprint
of 199,065,600). Sources are listed in ADR 0065.

## Conclusions

- Injection keeps the container exactly and costs one decode; it is the export path.
- The level follows Dolby's table, not an encoder's choice.
- Tests on generated media can prove every property but a camera's own boxes; the proof of
  concept covered those.
