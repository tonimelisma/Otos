# Vivid, learned from RAWs and the camera's own pictures of them

Date: 2026-12-17. Serves ADR 0088, APP-115 and APP-116. Measured on a Mac with macOS 27, with 189
Sony RAWs of a reference library, each beside the full-size 10-bit HEIF the camera wrote of the
same exposure in its Vivid Creative Look; no photo of it is in this repository.

## The question

Which values of sliders a person can see turn Apple's plain development of a RAW into the picture
Sony's Vivid makes of it, for every RAW at once?

## How the pairs were compared

- Each RAW was developed by `CIRAWFilter` (RAW 9) with no adjustment, its own white balance and
  lens correction, and each HEIF decoded by Image I/O at full size. The two were
  lined up and compared in small patches.
- The difference is CIEDE2000; about 1 is just visible side by side. A photo's number is the mean
  over its patches, "typical" the median photo's.
- The search minimized the difference over all photos together, by damped least squares. Strong colors are rare in photos, so each color of a grid was given a
  share of its own; without that a search settles on skin and walls and leaves flowers wrong.

## What it found

| Sliders | typical | typical, strong colors |
|---|---|---|
| Curve, All Colors, Color Mixer and Calibration, any value | 1.62 | 2.31 |
| the same, rounded to slider steps (what ships) | 1.64 | 2.33 |
| with the older Saturation slider in place of All Colors | 1.65 | 2.46 |
| photos left out of the search, values not rounded | 1.71 | 2.58 |

- **One set of values fits every RAW.** The camera's look does not read the photo, so neither does
  Vivid, and values learned without a photo fit it nearly as well as with it.
- **Curve needs red, green and blue bent alike, each by itself,** and free past white: what is
  above white in the camera's picture is part of its look (below).
- **All Colors acts on tones as the eye spaces them.** The older Saturation slider scales light, and
  with it a pink petal is twice as far off (4.6 against 2.8 to 3.0). Its meaning cannot change
  under photos already edited with it, so the Color Mixer has its own.

## White is 1.22 times white

The camera's HEIF is video range: full white is code 940 of 1023, and the picture goes on to 1019.
Image I/O decodes what is above 940 as light above white. In every sunlit part of these pictures
the camera's white is there, at 1.22 times white. They are SDR pictures: nothing in them says HDR,
and they have no gain map. Clipped at white, sunlight on a white cloth looked dull beside the
camera's. Curve's White at +37 puts a RAW's white at 1.2235.

## What is still different

- A strong blue-green is darker and deeper than the camera's (about 5).
- A pink is a little more purple (about 3).

Sliders that act on one hue at a time do not reach these without moving other colors.

## Not measured

Other cameras. The values take Apple's development as it is, which Apple matches across cameras, but
no pair from another maker was compared.
