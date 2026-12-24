# What Apple's default HDR of a RAW is, and what making it costs (2026-12-23)

Serves ADR 0093 and ADR 0094. Apple M1 Pro with 16 GB, macOS 27.2. ARWs of 6192 × 4128 already on the Mac,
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

## Where the two develops do not line up

Six of 1,492 previews drawn in 90 minutes logged peaks of 29 to 363 times white. Their stored maps
were lit in dark pixels along bright edges, most of them near the frame's border. One RAW repeats it
every time, at 228 times white with Vivid and 76 without. The same RAW with the decoder's lens
correction off peaks at 4.3, with 3 dark pixels lit in place of 2,793.

Seven RAWs without lens correction, by the SDR picture's brightest channel in linear light: under
0.15 no gain passes 0.14 stops at the 99.99th percentile, at neutral sliders, with Vivid and with
Highlights at -100. With Highlights at -100 the light above white starts to show at 0.25, where the
99.9th percentile is 1.15 stops. So a gain that starts at 0.1 and is whole at 0.25 takes the false
light of the darkest tones away and none of the real. With it that RAW peaks at 4.4. A misplaced
edge in a brighter tone still gets the ratio of the two: up to 2.7 stops in that RAW between 0.1
and 0.15, before the ramp, and 2.0 above it.

## How much of a photo each look lifts

Eight RAWs with Vivid at 2,560 pixels, the share of pixels lifted by more than half a stop:

| | Apple's default | The iPhone's curve |
|---|---|---|
| Seven of them | 0 to 0.99 % | 26 to 70 % |
| One with a large white area | 4.2 % | 46 % |

Two of the eight had no light above white, and no HDR under Apple's default.
