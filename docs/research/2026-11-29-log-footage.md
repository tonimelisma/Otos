# Log footage: the makers' curves, how cameras record them, and the road to HLG

Date: 2026-11-29. Research for issue #7's Log footage increment (ADR 0066). It answers, for
every maker whose log picture profile Otos converts: the published transfer function and gamut,
how a camera records the choice in its file, and how the conversion reaches BT.2100 HLG.

Labels: **[maker]** the camera maker's or standard body's own document; **[SDK]** the macOS 27.2
SDK headers; **[measured]** run on the development Mac (macOS 27.0.1, Xcode 27.2) for this note;
**[3rd]** third-party code or posts (colour-science `develop` 136aa0be, ExifTool 13.64 `master`
3d7a0538, FFmpeg `master` bfce5ca5, ACES `aces-dev`, MediaInfoLib), named where used. Real
camera files were not downloaded; the measurements use clips generated with AVFoundation.

## Summary

| Encoding | Curve source | Gamut | 18% grey (10-bit) | Recorded in MP4/MOV |
|---|---|---|---|---|
| Sony S-Log2 | Sony S-Log2 technical summary | S-Gamut | 347 | XAVC XML `CaptureGammaEquation` |
| Sony S-Log3 | Sony S-Log3 technical summary | S-Gamut3, S-Gamut3.Cine | 420 | XAVC XML `CaptureGammaEquation`, `CaptureColorPrimaries` |
| Canon Log, Log 2, Log 3 | Canon Log white papers (via ACES, colour-science) | Cinema Gamut, BT.2020, BT.709 | 351, 407, 351 | nothing documented |
| Panasonic V-Log (and V-Log L) | V-Log/V-Gamut Reference Manual Rev.1.0 | V-Gamut | 433 | nothing documented |
| Fujifilm F-Log, F-Log2, F-Log2 C | F-Log, F-Log2, F-Log2 C data sheets | F-Gamut (= BT.2020), F-Gamut C | 470, 400 | nothing documented |
| Nikon N-Log | N-Log Specification 1.0.0 | BT.2020 | 372 | nothing documented |
| DJI D-Log | D-Log and D-Gamut white paper | D-Gamut | 408 | nothing documented |
| DJI D-Log M | no formula published | none published | — | — |
| Apple Log, Apple Log 2 | Apple Log 2 White Paper v1.1 | BT.2020, Apple Wide Gamut | 500 (full range) | `logs` box in the sample entry |

Every curve below was checked numerically against its maker's own table by the conversion
kernel itself (`LogConversionTests`): each maker's 18% and 90% code values convert to 37.8% and
72.9% HLG, BT.2408's levels, within one code value of the tables' rounding.

## The HLG target

**[maker]** ITU-R BT.2100-3 (02/2025) Table 5, HLG OETF on scene-linear E in [0, 1]:
`E′ = √(3E)` for E ≤ 1/12, else `a·ln(12E − b) + c`, with a = 0.17883277, b = 1 − 4a =
0.28466892, c = 0.5 − a·ln(4a) = 0.55991073. Its Note 5b leaves the camera-to-E mapping open.

**[maker]** Report ITU-R BT.2408-9 (03/2026) Table 1, on a 1000 cd/m² HLG display: 18% grey
38% HLG, 90% white 73%, HDR Reference White (100% reflectance) 75%. §2.1 derives the chart
levels "using scene-light" from HDR Reference White. §7.13 normalises a scene-referred camera
signal so 1.0 is 100% diffuse white — the convention every maker's linear output below already
uses (0.18 = an 18% grey card).

**[maker]** BT.2408-9 §5.1 separates scene-light conversions, "based on the light falling on the
camera sensor", from display-light ones; Annex 7 gives the colorimetry route (source primary
matrix → XYZ → BT.2100, negatives clipped). Report BT.2390-12 §2.1 puts HLG's OOTF "in the
display", so a scene-light conversion applies none.

The conversion is therefore, for each pixel:
1. the maker's inverse curve, to scene-linear reflectance;
2. the maker's gamut → BT.2020 (normalised primary matrices, both D65, no adaptation);
3. × the gain **0.26496256042100724** = OETF⁻¹(0.75), which puts 100% at 75% HLG
   (18% → 37.83%, 90% → 72.92%) **[measured]**;
4. the HLG OETF, clipped to [0, 1].

HLG reaches 1.0 at 377% reflectance, 4.39 stops above grey **[measured]**; Apple Log holds 6.06
stops and D-Log 7.87, so their brightest highlights clip, as the camera's own HLG mode clips
them. A soft roll-off (BT.2407, BT.2390 §6.5) would be a curve of Otos's own; ADR 0066 rejects
it.

BT.2020 primaries **[maker]** R 0.708/0.292, G 0.170/0.797, B 0.131/0.046, D65 0.3127/0.3290.
Its primary matrix at full precision **[measured]**:

```
0.6369580483  0.1446169036  0.1688809752
0.2627002120  0.6779980715  0.0593017165
0.0000000000  0.0280726930  1.0609850577
```

## How macOS handles a log clip

- **[SDK]** `kCMFormatDescriptionTransferFunction_*` has no log curve. Core Media names Apple's
  own in a separate key, `kCMFormatDescriptionExtension_LogTransferFunction` (macOS 14.2), with
  `kCMFormatDescriptionLogTransferFunction_AppleLog` = `com.apple.rec2020.apple-log` and
  `…_AppleLog2` = `com.apple.apple-wide-gamut.apple-log` (macOS 27). `AVVideoSettings.h`: write
  Apple Log with BT.2020 primaries, the 2020 matrix and no transfer function; Apple Log 2 with
  neither primaries nor transfer.
- **[measured]** Core Image tags a decoded frame whose stream names no transfer function as
  sRGB — in a frame from `AVAssetReader` and in a video composition's `sourceImage` alike — and
  linearises it with the sRGB curve. `matchedFromWorkingSpace(to: sourceImage.colorSpace)` gives
  back the R′G′B′ exactly: a generated ProRes 422 HQ clip read back within one 10-bit step
  (≤ 0.0011) of the values written.
- **[3rd]** Apple DTS (Developer Forums 853370, 2026-10): there is no public API that converts
  Apple Log to BT.709 or HLG; tagging a buffer does not change Core Image output.
- **[measured]** `CIColorCube` is not precise enough: a float cube's cells are stored at 8 bits
  (0.123456 read back as 0.12157) and clamped to [0, 1] (1.3 read back as 1.0).
- **[measured]** A Metal kernel compiled from source (`CIKernel.kernels(withMetalString:)`,
  `[[stitchable]]` functions) computes in float without clamping: 1.3 s the first time, 80 ms
  with the shader cache warm. A build-time metallib needs Xcode's separately downloaded Metal
  toolchain (`xcodebuild -downloadComponent MetalToolchain`), which is not installed.
- **[measured]** Core Image's `itur_2100_HLG` space clamps a signal at 1.0 and maps 75% HLG to
  linear 1.0 (203 cd/m²) and 100% to 4.926 (1000/203): display light with the BT.2100 OOTF.

## Range: what the curve's "code value" is

Every maker but Apple writes its curve on the stored 10-bit code value over 1023, and quotes an
"IRE" that is that code on a legal-range waveform, (code − 64)/876 **[maker]**: Panasonic §3.3
`in = IN10BIT/1023` (V-Log grey 433, "42%"); Fujifilm (F-Log grey 470, "46%"; its Ver.1.0 FAQ
calls F-Log full range); Nikon (grey "around 372", "approximately 35%"); DJI (grey 408 = y·1023);
Sony (S-Log3 grey 420, "41%"). A full-range file stores code = R′ × 1023, a video-range file
code = 64 + 876 R′, so the conversion recovers the code from the decoded R′ and the file's
`FullRangeVideo`. Panasonic fixes V-Log MP4/MOV to [0–1023] and ProRes to [64–940] **[maker]**.

Apple writes its curve on the normalised signal P, and prints its table "10 bit, full range"
(grey 0.488272 → 500) **[maker]**: P is R′ in either range. Whether an iPhone writes its
ProRes Log full or video range was not verified on an iPhone file.

## Apple Log and Apple Log 2

**[maker]** Apple Log 2 White Paper, Version 1.1, September 2025 (Part 028-00834; read from
Apple's PDF as attached to colour-science issue #1428): Apple Log 2 "uses the Apple Log
transfer function". The 2023 Apple Log Profile White Paper needs a developer sign-in and was not
read; its constants are the same in colour-science and the ACES IDT
`IDT.Apple.AppleLog_BT2020` **[3rd]**.

```
P = γ·log2(R + β) + δ      R ≥ Rt
P = c·(R − R0)²            R0 ≤ R < Rt
P = 0                      R < R0
R0 = −0.05641088, Rt = 0.01, c = 47.28711236, β = 0.00964052, γ = 0.08550479, δ = 0.69336945
Inverse: R = 2^((P − δ)/γ) − β (P ≥ c·(Rt − R0)² = 0.2085553); √(P/c) + R0 below; R0 below 0
```

Check values (full range): 0% 0.150477 (154), 18% 0.488272 (500), 90% 0.681686 (697), 1200%
1.0. Apple Log's gamut is BT.2020 **[SDK]**; Apple Wide Gamut **[maker]** R 0.725/0.301,
G 0.221/0.814, B 0.068/−0.076, D65, no matrix published. AWG → BT.2020 **[measured]**:

```
 1.028101  0.098979 -0.127080
 0.002520  1.170850 -0.173370
-0.022088 -0.064050  1.086138
```

**How it is recorded [measured].** AVAssetWriter on macOS 27 writes the identifier as a plain
box `logs` (no version or flags) among the visual sample entry's children, its payload the ASCII
identifier with no terminator: `colr` nclc 9/2/9 then `logs` "com.apple.rec2020.apple-log"
(size 35) for Apple Log, nclc 2/2/9 then "com.apple.apple-wide-gamut.apple-log" (size 44) for
Apple Log 2, in ProRes 422 HQ and HEVC `.mov`. **An `.mp4` loses it**: the writer drops `logs`.
FFmpeg, MediaInfo and ExifTool do not read `logs` **[3rd]**. Real iPhone files were not
inspected; LogForge's release notes describe the same box in an iPhone 15 Pro Max original
**[3rd]**.

## Sony S-Log2, S-Log3

Sony's S-Log3 technical summary and S-Log2 technical paper refuse automated fetches; their
formulas and tables come from Sony's own ACES input transforms in `ampas/aces-dev` v1.3, each
headed "Provided by Sony Electronics Corp." **[maker]**, and agree with colour-science and
OpenColorIO **[3rd]**.

S-Log3, on CV/1023 with reflectance in and out:

```
encode: (420 + log10((x + 0.01)/(0.18 + 0.01))·261.5)/1023     x ≥ 0.01125
        (x·(171.2102946929 − 95)/0.01125 + 95)/1023            below
decode: 10^((CV − 420)/261.5)·0.19 − 0.01                       CV ≥ 171.2102946929
        (CV − 95)·0.01125/(171.2102946929 − 95)                 below
```

Check values 95/420/598 (Sony's "41%" and "61%" are IRE, (CV − 64)/876). CV 940 decodes to
1849% reflectance, CV 1023 to 3842% **[measured]**.

S-Log2 is S-Log's curve on a rescaled input, on the legal axis t = (CV − 64)/876:
`t = 0.432699·log10(x′ + 0.037584) + 0.616596 + 0.03` with `x′ = (x·155/219)/0.9` (the toe
`x′·5 + 0.030001222851889303` below 0). Check values 90/347/582. Sony's 12-bit transform is the
same curve on 12-bit codes.

Gamuts, D65: S-Gamut and S-Gamut3 share R 0.730/0.280, G 0.140/0.855, B 0.100/−0.050;
S-Gamut3.Cine R 0.766/0.275, G 0.225/0.800, B 0.089/−0.087. The normalised primary matrices
match colour-science's matrices, which cite Sony's matrix workbook, to ten decimals.

**Recorded [3rd, from Sony firmware].** XAVC S/HS MP4 carries Sony's non-real-time XML in a
`meta` box with handler `nrtm` and an `xml ` child (at the top level, or inside `moov`), the
same document as the `M01.XML` sidecar:
`<Item name="CaptureGammaEquation" value="s-log3-cine"/>`,
`<Item name="CaptureColorPrimaries" value="s-gamut3-cine"/>`, `CodingEquations` `rec709`.
A Ghidra decompile of ILCE-7M4 firmware 6.02 (`HeMu32/XAVC_Write`) gives the camera's full
vocabulary: gamma `s-log`, `s-log2`, `s-log3`, `s-log3-cine`, `rec709`, `rec709-xvycc`,
`rec2020`, `rec2100-hlg`, `hlg-slog3ootf`, `s-cinetone`, `user1`–`user9`, `ex-cine1`–`4`,
`hg…`, `nxcam-…`; primaries `rec709`, `rec2020`, `s-gamut`, `s-gamut3`, `s-gamut3-cine`.
In 295 real sidecars on public repositories, `s-log3-cine` / `s-gamut3-cine` appears on ILCE-7M3,
ILCE-6700, FX3 and FX6; one hand-written file spells `S-Gamut3.Cine`, so matching ignores case
and `.` for `-`. `s-log3-cine` names S-Gamut3.Cine itself. `hlg-slog3ootf` is "Hybrid Log-Gamma
with S-Log3 OOTF" (Sony's `rtmd` names): an HLG signal, as in MediaMetadata's committed A6700
fixture. The same choice is in the per-frame `rtmd` track and in XAVC MXF as SMPTE ULs.

## Canon Log, Log 2, Log 3, Cinema Gamut

Canon's white papers refuse automated fetches; the constants come through colour-science, the
Academy's ACES transforms and OpenColorIO, which agree **[3rd]**, and colour-science's tests
reproduce Canon's 2012 Canon-Log code-value table. Canon's linear is 90% white = 1.0, so
reflectance = 0.9 × Canon linear. In the v1 form, on y = (CV − 64)/876:

```
Canon Log:   y = 0.529136·log10(10.1596x + 1) + 0.0730597
Canon Log 2: y = 0.281863093·log10(87.09937546x + 1) + 0.035388128
Canon Log 3: y = 0.42889912·log10(14.98325x + 1) + 0.069886632   x > 0.014
             y = 2.3069815x + 0.073059361                        |x| ≤ 0.014
             y = −0.42889912·log10(−14.98325x + 1) + 0.07623209  x < −0.014
(each mirrored for negative x; x = reflectance/0.9)
```

Canon's v1.2 constants (2020 input transform) are the same curves written on CV/1023.
Check values: Canon Log 128/351/614 **[maker table via 3rd]**; Canon Log 2 95/407.4/575.2 and
Canon Log 3 128/351.3/577.5 computed from the formulas, since Canon's own table was not read.
Cinema Gamut R 0.740/0.270, G 0.170/1.140, B 0.080/−0.100, D65; Canon publishes no matrix. The
EOS-1D X Mark III manual offers BT.709, BT.2020 or Cinema Gamut with Canon Log, Cinema Gamut
with Canon Log 3 only.

**Recorded:** nothing public. Third-party parsers find `CNLG`/`CNLC` in the Canon `uuid` box's
`CNOP` (XF-AVC S, citing a non-public Canon specification), per-frame tags `0xe211`/`0xe212`,
and MakerNote `0x4026` `LogInfo` (seen on CRM files, not confirmed in MP4). Adobe detects
Canon Log only from MXF.

## Panasonic V-Log, V-Gamut

**[maker]** Panasonic "V-Log/V-Gamut Reference Manual" Rev.1.0, 2014-11-28. V-Log L on the Lumix
GH5-series complies with it (GH5M2 manual).

```
out = 5.6·in + 0.125            in < 0.01
out = 0.241514·log10(in + 0.00873) + 0.598206
Decode: (in − 0.125)/5.6 for in < 0.181; 10^((in − 0.598206)/0.241514) − 0.00873 otherwise
```

Check values: 0% 128, 18% 433, 90% 602. V-Gamut R 0.730/0.280, G 0.165/0.840, B 0.100/−0.030,
D65; the published RGB → XYZ matrix
`[0.679644 0.152211 0.118600; 0.260686 0.774894 −0.035580; −0.009310 −0.004612 1.102980]` is the
normalised primary matrix to six decimals **[measured]**.

**Recorded:** nothing documented. A GH5 V-Log L MP4 is tagged BT.709/BT.709/BT.709, full range
(MediaInfo dump, Adobe Community 2017) **[3rd]**. ExifTool decodes MakerNote `PhotoStyle` 17 as
"V-Log" from the `udta`/`PANA` Exif block, but whether videos carry it is unverified **[3rd]**.
FFmpeg's `AVCOL_TRC_V_LOG` comes only from MXF's SMPTE ST 2115 labels **[3rd]**.

## Fujifilm F-Log, F-Log2, F-Log2 C

**[maker]** F-Log Data Sheet Ver.1.0 (2016) and 1.1 (2022), F-Log2 Data Sheet Ver.1.0 (2022),
F-Log2 C Data Sheet Ver.1.0 (2024-11).

```
F-Log:  a 0.555556, b 0.009468, c 0.344676, d 0.790453, e 8.735631, f 0.092864,
        cut1 0.00089, cut2 0.100537775223865
F-Log2: a 5.555556, b 0.064829, c 0.245281, d 0.384316, e 8.799461, f 0.092864,
        cut1 0.000889, cut2 0.100686685370811
out = c·log10(a·in + b) + d (in ≥ cut1); e·in + f below
Decode: (10^((in − d)/c))/a − b/a (in ≥ cut2); (in − f)/e below
```

Check values: F-Log 95/470/705, F-Log2 95/400/570. F-Log2 C's curve "is identical to that of
F-Log2"; its gamut is F-Gamut C, R 0.7347/0.2653, G 0.0263/0.9737, B 0.1173/−0.0224, D65. F-Log
and F-Log2's gamut is BT.2020's primaries. Fujifilm publishes no matrices.

**Recorded:** nothing documented. ExifTool decodes MakerNote `VideoRecordingMode` (0x3803)
0x10 F-log, 0x20 HLG, 0x30 F-log2, reached through MOV `udta`/`MVTG`, with no value for F-Log2 C;
whether videos carry it is unverified **[3rd]**.

## Nikon N-Log

**[maker]** Nikon "N-Log Specification Document" 1.0.0, 2018-09-01, on 10-bit code values x:

```
y = (x/650)³ − 0.0075   (x < 452);   y = exp((x − 619)/150) otherwise
x = 650·(y + 0.0075)^(1/3) (y < 0.328);   x = 150·ln(y) + 619 otherwise
```

No 0/18/90 table is printed; the formula gives 127.23/372.03/603.20, and Nikon's technical guide
says 18% grey sits "around 372". The gamut is BT.2020 with D65 ("same as" BT.2020). N-Log is
recorded in H.265 10-bit and ProRes 422 HQ MOV.

**Recorded:** nothing. ExifTool decodes no tone-mode field from MOV `NCDT`/`NCTG`; its
`MovieToneMap` (0 SDR, 1 HLG, 2 N-Log) comes from Z 9 still images only **[3rd]**.

## DJI D-Log, D-Log M

**[maker]** "White Paper on D-Log and D-Gamut of DJI Cinema Color System" (Zenmuse X7, 2017;
Zenmuse X9 Rev.1.0, 2022-02, same formula):

```
out = 6.025·in + 0.0929                               in ≤ 0.0078
out = log10(in·0.9892 + 0.0108)·0.256663 + 0.584555   otherwise
Decode: (x − 0.0929)/6.025 (x ≤ 0.14); (10^(3.89616x − 2.27752) − 0.0108)/0.9892 otherwise
```

Check values (y·1023): 95/408/586. D-Gamut R 0.71/0.31, G 0.21/0.88, B 0.09/−0.08, D65; DJI's
printed matrix agrees with the normalised primary matrix to the fourth decimal **[measured]**.

**D-Log M has no published formula or gamut**: DJI publishes only D-Log M → Rec.709 LUTs, which
are display looks. Otos does not convert it.

**Recorded:** nothing documented. Third-party reverse engineering finds a `djmd` protobuf field
(19 = D-Log M on a DJI Flip) and a QuickTime key `com.dji.camera.ColorGammaSxS` on Osmo Pocket 4,
unverified on other models; DJI tags `colr` BT.709 even for D-Log **[3rd]**.

## Real clips read

MediaMetadata's log-encoding reader (MM-051) on six local real clips, read in place
**[measured]**: three Sony a6700 HLG clips (HEVC MP4, `CaptureGammaEquation` `hlg-slog3ootf`,
`CaptureColorPrimaries` `rec2020`) and three iPhone Dolby Vision clips (HEVC MOV) all report no
log encoding, as they must. No real log clip was available; the log paths are verified on
generated clips (`LogConversionTests`, `MediaEnricherTests`).

## What Otos reads, and what is left to the menu

MediaMetadata reports the encoding from Apple's `logs` box and Sony's XML. Every other maker's
clip is Automatic with nothing detected, and the Edit pane's menu names its encoding. A maker's
field here marked "unverified" becomes a detection only once a real file shows it.
