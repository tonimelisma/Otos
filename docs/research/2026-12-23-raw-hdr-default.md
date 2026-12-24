# What Apple's default HDR of a RAW is, and what making it costs (2026-12-23)

Serves ADR 0093. Apple M1 Pro with 16 GB, macOS 27.2. ARWs of 6192 × 4128 already on the Mac,
developed with RAW9 as `ImageRenderer` does. Otos was converting other RAWs meanwhile, so the times
are of a busy machine; the options were rotated from file to file so each met the same load.

## Time, five RAWs (medians)

| How the gain is made, after the picture (3.6 s) | Time |
|---|---|
| Full develop, half-size map | 3.5 s |
| Full develop, full-size map | 3.6 s |
| Half-size develop, half-size map | 2.1 s |
| No second develop, a tone curve alone | 0.03 s |
| `heifRepresentation` with `.hdrImage`, its HEIF written | 4.2 s |

The half-size develop differed from the full one by 0.04–0.5 stops at the 99th percentile. The
curve alone differed from the curve with the decoder's highlights by 0–0.22 stops at the 99th
percentile and up to 2.2 at the most.

## What Core Image writes, four RAWs

Given the SDR picture and the develop at `extendedDynamicRangeAmount` 1 as `.hdrImage`:

- an ISO gain map of the picture's own size, 8-bit gray, gamma 1;
- `GainMapMax` within 0.005 stops of the `AlternateHeadroom`: the headroom is the photo's own
  (0.46–1.57 stops), not a fixed one;
- decoded to HDR, it is the extended develop within 0.014–0.036 stops at the median;
- the filter's output names no `contentHeadroom` (0), so the headroom has to be measured.

## In a conversion

During an import of 157 RAWs, 73 conversions took a median of 6.3 s to develop, 2.7 s of it the
gain, after waiting 2.8 s for a thumbnail's develop between each two. Beside description requests
(604 of 664 s) a develop took 6.3 s; the six with next to none beside them, 4.5 s.
