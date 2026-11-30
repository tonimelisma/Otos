# 0066. Log footage is converted to HLG with each maker's published transform

- Status: accepted; the override (`LogEncodingChoice`, the Log line) is superseded by
  [ADR 0071](0071-the-source-stage-and-the-source-line.md)
- Date: 2026-11-29

## Context and problem

A camera's log picture profile (Sony S-Log, Canon Log, Panasonic V-Log, Fujifilm F-Log, Nikon
N-Log, DJI D-Log, Apple Log) records a flat, grey picture meant to be converted, and macOS
cannot convert it: Core Media's transfer functions stop at BT.709, BT.2020, HLG, PQ, linear and
sRGB, Core Image tags a log frame as sRGB, and Apple confirms there is no public API for the
conversion. The owner decided (issue #7, 2026-11-29) that Otos shows log footage converted to HLG
with its maker's published transform everywhere it shows the clip, below Auto and every
adjustment, with a menu in the Edit pane for clips whose metadata is missing or wrong. This
record decides how a clip's encoding is known, what the conversion is, and how it runs
(`docs/research/2026-11-29-log-footage.md`; APP-102, ENR-038).

## Decision drivers

- The makers' published curves and gamuts, never Otos's own look, and no maker's LUT files
  (they are display looks, sized and licensed per maker).
- One owner of the conversion; every surface that shows or exports a converted frame calls it.
- 10-bit HDR precision: no banding, no clamping before the output.
- Only the camera's own metadata identifies log; MediaMetadata owns every fact read from bytes
  (ADR 0039).
- Works on a Mac and a CI runner as installed, with nothing extra to download.

## Considered options

### Detection: the camera's metadata, read by MediaMetadata

- Good: Apple writes Core Media's `LogTransferFunction` in a `logs` box of the video sample
  entry (`com.apple.rec2020.apple-log`, `com.apple.apple-wide-gamut.apple-log`; measured), Sony
  writes `CaptureGammaEquation` and `CaptureColorPrimaries` in its XAVC XML; both are exact.
- Bad: Canon, Panasonic, Fujifilm, Nikon and DJI document no log identifier for MP4/MOV. The
  candidates (Panasonic's MakerNote `PhotoStyle`, Fujifilm's `VideoRecordingMode`, DJI's
  `com.dji.camera.ColorGammaSxS` and `djmd` field) are third-party findings unverified on a
  video file, so their clips are Automatic with nothing detected and the user picks the
  encoding.
- Failure modes: a clip whose camera wrote nothing plays flat until the user picks one.

### Detection: guessing from the picture or the colour tags

- Bad: a flat picture is not proof of log, and the codec tags say BT.709 or "unspecified" for
  every maker's log. A wrong guess converts a clip that was never log. Rejected.

### Conversion: BT.2408's scene-light route

- Good: ITU-R BT.2408-9 §5.1 and Annex 7 describe exactly this case, a scene-referred camera
  signal to HLG: the maker's inverse curve to scene-linear reflectance, the maker's gamut to
  BT.2020, the gain that puts 100% reflectance at HDR Reference White (75% HLG), the BT.2100 HLG
  OETF, negatives and overs clipped. BT.2390-12 §2.1 keeps the OOTF in the display. 18% grey
  lands at 37.8% HLG, 90% white at 72.9%, as BT.2408's Table 1 says.
- Bad: HLG ends 4.39 stops above grey (377% reflectance), and log curves hold 6 to 8 stops, so
  the brightest highlights clip, as they do on a camera recording HLG itself.
- Failure modes: a clip exposed for highlights far above reference white loses them.

### Conversion: a soft highlight roll-off (BT.2407, BT.2390 §6.5)

- Good: keeps highlight detail above 377%.
- Bad: a curve of Otos's own, which is not the maker's transform the owner chose, and which
  makes every converted clip differ from the same scene shot in the camera's HLG mode. Rejected.

### Implementation: a Metal Core Image kernel compiled from source at first use

- Good: float precision and no clamping until the output (measured on macOS 27); the makers'
  formulas as written; one source for every curve. The gamut matrix is computed in Swift from
  the published primaries and passed in.
- Bad: compiling costs about 1.3 s the first time in a process, 80 ms with the shader cache
  warm.
- Failure modes: a compile failure is logged once (`op=logConversion.kernel outcome=failed`)
  and thrown to every caller.

### Implementation: `CIColorCube` built from the formulas

- Bad: measured on macOS 27, a cube stores 8-bit cells and clamps to [0, 1] even from float
  data, which bands 10-bit HDR. Rejected.

### Implementation: a kernel compiled into the build

- Bad: Xcode 27 builds Metal only with its separately downloaded Metal toolchain, which neither
  the development Mac nor the CI image carries. Rejected.

## Decision

MediaMetadata reports a video's recorded log encoding as a typed fact (`VideoInfo.logEncoding`:
a `LogCurve` and, when the file names it, a `LogGamut`), and Otos stores it as reported.
`LogConversion` is the one owner of the conversion: BT.2408's scene-light route with each
maker's published curve and primaries, in one Metal Core Image kernel compiled from source at
first use.

The details the makers' documents settle:
- A maker that writes its curve on stored 10-bit code values (Sony, Canon, Panasonic, Fujifilm,
  Nikon, DJI) is read from the code value the file stored, recovered from R′G′B′ and the file's
  `FullRangeVideo`; Apple writes its curve on the normalised signal, which is R′ in either range.
- A file that names the curve and not the gamut gets the maker's pairing (`defaultGamut`):
  S-Log2 with S-Gamut, S-Log3 with S-Gamut3.Cine, Canon Log with Cinema Gamut, V-Log with
  V-Gamut, F-Log and F-Log2 with F-Gamut, N-Log with BT.2020, D-Log with D-Gamut, Apple Log with
  BT.2020.
- A variant that only changes the gamut is the curve with that gamut: Apple Log 2 is Apple Log
  with Apple Wide Gamut, F-Log2 C is F-Log2 with F-Gamut C.
- DJI publishes no formula for D-Log M, so it is not an encoding Otos converts.

## Consequences

- A log clip's frames go through `LogConversion.hlg(from:fullRange:)` before Auto and every
  adjustment; the surfaces (player, thumbnails, Edit pane, edited export) call it from the video
  composition that applies a recipe.
- A clip that is not log, or one whose encoding is unknown and the user has not picked, is shown
  as recorded.
- The person's choice is the recipe's `logEncoding` (`LogEncodingChoice`: an encoding, or as
  recorded), nil for Automatic; it decides the conversion over what the file records, is not
  an edit of the pixels, and is set from the Edit pane's Log line (APP-104).
- Adding a maker is a curve in the kernel, a `LogCurve` in MediaMetadata, primaries if it brings
  a gamut, and its detection in MediaMetadata once a file shows where the camera records it.

## Confirmation

- `LogConversionTests` (APP-102): each maker's published check values land on BT.2408's levels;
  the makers' forward curves round-trip through the kernel for every curve and gamut; the
  normalised primary matrices match Panasonic's, DJI's and BT.2020's published ones; generated
  Apple Log, Sony S-Log3 and Panasonic V-Log clips convert from the file.
- `MediaEnricherTests.aVideosLogEncodingIsStoredAsTheLibraryReportsIt` (ENR-038), and
  MediaMetadata's MM-051 and MM-052.

## Retirement proof

Apple shipping a Core Image or Core Media conversion for every maker's log that reproduces the
makers' published values, or the owner choosing a different target than HLG.

## Reversal plan

Remove the conversion call from the composition and delete `LogConversion`; the stored
encoding is overlay that a later reader can drop. Nothing on disk or in the catalog schema
depends on it.
