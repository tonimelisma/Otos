# 0069. Edited video export: the source's format, its container rewritten, Dolby Vision added

- Status: accepted
- Date: 2026-11-29

## Context and problem

Issue #7's owner decisions (2026-11-28): an edited video's export keeps the source's colour,
transfer function, bit depth, size, frame rate, container and codec where Apple has an encoder;
only the video track is re-encoded, and only when the edit changes pixels; sound, other tracks
and container metadata are copied unchanged; HLG exports carry Dolby Vision 8.4; encoding
happens on export or hand-off, with its progress in the status bar. MED-006 states the behavior.

Before this decision `MediaFileWriter.writeVideo` exported an edit with `AVAssetExportSession`'s
`HEVCHighestQuality` or `HighestQuality` preset (the encoder's default bitrate, far below a
camera's), always as QuickTime, and cut a trim by passthrough. Both drop a camera's `rtmd`
track, `uuid` boxes and XML `meta` and the exact edit list, as ADR 0067 found for
`AVAssetWriter`. ADR 0067 already rewrites a camera's container at the box level to add Dolby
Vision to an unedited clip.

Measured for this decision (docs/research/2026-11-29-edited-video-bitrate.md): Apple's HEVC
encoder writes Dolby Vision for HLG at 4:2:0 but not at 4:2:2, though the composed frames carry
the metadata in both; at the source's own bitrate a re-encode keeps PSNR-Y near 48 dB.

## Decision drivers

- The export is the source, changed only where the edit changes it: same format, same tracks,
  same boxes.
- A trim applies to every track, and what it cuts away is gone from the file, not hidden: a
  person who trims a clip to share it does not share the sound of what they cut.
- One path for every source: 4:2:0 and 4:2:2, MP4 and QuickTime.
- An export never fails for a container a rewrite cannot keep; it then keeps less.

## Considered options

### Keep `AVAssetExportSession` with a custom bitrate

- Good: little code.
- Bad: presets cannot set the bitrate; the container loses every track and box AVFoundation does
  not model; QuickTime only.
- Failure modes: a camera clip's lens, gyro and GPS metadata silently gone from every edited
  export.

### `AVAssetWriter` for the whole file (video re-encoded, other tracks passed through)

- Good: AVFoundation writes the container.
- Bad: drops `rtmd`, `uuid`, XML `meta`, `dvvC` (ADR 0067); interleaving several inputs needs
  concurrent feeding of non-`Sendable` inputs.
- Failure modes: as above.

### Re-encode the video alone, then rewrite the source's container around it (chosen)

- Good: every other byte is the source's; a trim cuts each track's sample tables and writes edit
  lists, so every track stays in step to the tick and keeps only what is shown (a video from
  the sync sample before the cut, a sound track one packet early for its decoder); Dolby Vision
  is added by the same RPU injection as ADR 0067, for every chroma format.
- Bad: the writer must know how to cut each sample table; one it does not know is refused.
- Failure modes: a refused container (fragmented, two video tracks, an edit list that changes
  speed inside the trim, an unknown sample table in a cut track) is written by AVFoundation
  instead — the video and the sound, the container metadata AVFoundation reads, no other track,
  no Dolby Vision — and the refusal is logged (`op=video.write phase=containerRefused`). An
  encode whose video track holds a different number of frames than the source's range (a
  reader or encoder that lost frames, seen on a loaded CI runner) fails the item rather than
  shipping a short video (`VideoEncoder.EncodeError.framesMissing`, logged as
  `op=video.encode phase=framesMissing`; every encode logs its counts at `phase=finish`).

## Decision

Re-encode the video alone and rewrite the source's container around it (`MediaFileWriter`,
`VideoEncoder`, `MovieContainerWriter`, `DolbyVisionExport`):
- **Format** (`VideoEncodingFormat`): HEVC stays HEVC at its bit depth and chroma format, H.264
  stays H.264, ProRes keeps its flavour; HDR or 10-bit H.264 and every other codec become HEVC.
  Colour is the composition's: the source's, or HLG BT.2020 for a converted log clip (ADR 0066).
  Frames are timed by the source track, so frame rate and timing are the source's.
- **Bitrate** (`VideoBitrate`): the source's rate scaled by the share of its pixels the edit
  keeps, at ratio 1 — the measured knee, and an export the size of the source's range.
- **Container** (`MovieContainerWriter`, generalised from ADR 0067's insertion writer): one
  writer for every rewrite. It keeps the original's top-level boxes, `moov` children and each
  track's boxes, lays the kept samples out in one new `mdat` chunk by chunk, and rewrites only
  the tables that change. Tables are kept as the file writes them (runs, chunks, one size for
  all samples), so a million-sample PCM track costs a few runs.
- **What the file says it is** (`RecordedLogClaim`): a log clip is written as HLG, and the
  camera's XML kept beside it would still say S-Log3. A reader that believes the XML converts
  the picture a second time, so the three items that name the recording are rewritten to what
  the maker's cameras write for HLG, and the box's sizes with them; the writer takes whole
  replacement boxes by the original's offset. MediaMetadata also reports no log encoding from
  that XML for a video whose colour tags name HLG or PQ, for files other software wrote.
- **Trim without an edit**: the same rewrite of the original's samples, no re-encode.
- **Remove location**: the same rewrite, dropping every box that can carry a place — `meta`,
  `udta` and `uuid` at any level, every track but video and sound (places ride in timed
  metadata, a 360 camera's `camm` track, a dashcam's subtitles), and every top-level box but
  `ftyp`, `wide`, `moov` and `mdat`. A camera's XML `meta` carries an `ExifGPS` group and its `rtmd`
  track per-frame GPS, so a box is dropped whole rather than filtered.
- **Dolby Vision** is an export's, never a hand-off's (issue #7: "Dolby Vision is an export
  feature"): a re-encode turns the encoder's insertion off, then decodes the encoded video once
  through a composition that generates the metadata (`perFrameHDRDisplayMetadataPolicy =
  .generate`, ADR 0067's pass) and appends each frame's RPU to its encoded sample with `dvvC`
  at the level of Dolby's table. AVFoundation generates no metadata for frames a custom
  compositor draws (measured: the first composed frame carried none), so the metadata cannot
  come from the edit's own pass. A trim of an unedited HLG clip decodes its kept range once.
- **Frames**: a re-encode's range runs from the first source frame that starts inside the
  trim to the start of the first after it. The composition draws a frame at the range's start
  even between two source frames; on a camera clip trimmed at 2 s (59.94 fps) that gave the
  encoder an extra frame a tick long, a stream that read as 600 fps and no Dolby Vision level.
- **Progress and room**: the encode reports seconds encoded (`Encoding video: 0:12 of 0:45`,
  DES-094), then an HLG export's metadata pass its own (`Adding Dolby Vision: …`) and stops at the next frame when cancelled; free space is checked for the estimate
  (the encode and the file it goes into, held at once) before encoding, and for the exact size
  before writing.

## Consequences

- An edited, trimmed or location-stripped export keeps a camera's metadata tracks and boxes,
  and is an MP4 when its source is.
- `AVAssetExportSession` remains only as the writer for containers the rewrite refuses, with
  the passthrough preset; no export preset re-encodes.
- A hand-off of an edited video is the same file as its export, without Dolby Vision and with
  location kept.
- Boxes that describe the recording (Sony's `PROF` `uuid`, the XML's duration and frame size)
  are kept as the camera wrote them even after a trim or crop: they are the camera's record,
  and Otos does not rewrite what it does not own.

## Confirmation

`OtosTests/EditedVideoExportTests.swift` (MED-006): container, sound and timed-metadata samples
and camera boxes kept, format and Dolby Vision on 4:2:0 and 4:2:2, SDR stays SDR, a trim cuts
every track, a trim between frames encodes whole frames, a trim alone re-encodes nothing,
location removal, cancel, the encode's queue,
the room checks, the AVFoundation fallback, the bitrate rule and the status line.
`OtosTests/DolbyVisionExportTests.swift` (MED-005) keeps ADR 0067's byte-for-byte checks on the
generalised writer.

## Retirement proof

Apple's `AVAssetWriter` (or a successor) writes a camera's timed-metadata tracks, `uuid` and
XML `meta` boxes, exact edit lists and an added `dvvC`, shown by a test copying such a file.

## Reversal plan

Return `MediaFileWriter.writeVideo` to `AVAssetExportSession` with the passthrough preset for
trims and an `AVAssetWriter` encode for edits; delete the cut paths of `MovieContainerWriter`.
A day's work; exports would again lose camera metadata.
