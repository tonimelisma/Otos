# HEICs of RAWs under 16 MB (2026-12-30)

Messaging apps' web clients take photos up to about 16 MB. How large are the HEICs Otos makes of
RAWs, and what brings 99% of them under 16,000,000 bytes? Relied on by ADR 0098.

## What was measured

862 conversions of 26 MP RAWs in one library, written at quality 0.92 with an 8-bit gain map of the
picture's own size. 421 of them had their bytes on the Mac; their sizes are a little larger than
the whole set's. The originals were read and nothing of them was written; encodes were in memory,
through Image I/O on macOS 27.

| | median | p95 | p99 | largest | 16 MB or more |
|---|---|---|---|---|---|
| all 862 | 12.5 MB | 20.7 MB | 27.4 MB | 30.6 MB | 187 (22%) |

Encoding a file again at 0.92 gave 0.99–1.00 of its size, so the encodes below stand for real ones.

## Quality alone does not reach it

The full-size map takes 9.2 MB at the median of the 45 largest files (10–13 MB in the very largest)
and 5.2 MB in files taken at random, and the quality does not change it. At half the width and
height it takes 2.5 MB and 1.2 MB. Storing both of its forms costs 0.1 MB over storing one.

The 45 largest of the 421:

| Quality | Largest, whole map | 16 MB or more | Largest, half map | 16 MB or more |
|---|---|---|---|---|
| 0.92 | 30.6 MB | 45 | 20.8 MB | 22 |
| 0.90 | 28.0 MB | 45 | 18.3 MB | 13 |
| 0.88 | 25.8 MB | 43 | 16.0 MB | 1 |
| 0.86 | 24.0 MB | 25 | 14.3 MB | 0 |
| 0.80 | 22.5 MB | 22 | 12.8 MB | 0 |
| 0.60 | | 14 | | |

None of 18 files taken at random reached 16 MB with a half map at any of these qualities.

## What it costs to look at

Every one of the 421 maps was halved and doubled again, and the change in light weighted by the
picture. Six photos were then written both ways: the two that changed most, three with fine bright
detail or a large file, and an ordinary one. In the 1500 × 1000 pixels that changed most, single
sharp highlights (hair against the sky, gaps between leaves) are softer and the area is 1–2% dimmer;
the map does not move against the picture. The owner compared the six pairs, whole and as
close-ups, and accepted the smaller ones.

## Not measured

The 441 conversions whose bytes were in the cloud alone; cameras of more than 26 MP; JPEG.
