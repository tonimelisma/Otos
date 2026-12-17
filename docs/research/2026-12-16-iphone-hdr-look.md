# The iPhone's HDR look, and what it takes to make it

Date: 2026-12-16. Serves ADR 0087, APP-114 and ENR-041. Measured on a Mac with macOS 27 and a
display that reaches 16 times white, with stills from a reference library; no photo of it is in
this repository.

## What an iPhone writes

Read with Image I/O from an iPhone 18 Pro's HEICs: an 8-bit Display P3 SDR picture, and an
8-bit gray gain map of half its width and height, stored twice, as the ISO 21496-1 map
(`kCGImageAuxiliaryDataTypeISOGainMap`) and as Apple's older one
(`kCGImageAuxiliaryDataTypeHDRGainMap`). An iPhone 12 Pro on iOS 17.5 writes only the older one.
An app that knows neither shows the SDR picture.

## How bright an iPhone makes each tone

For 258 iPhone 18 Pro photos, the HDR picture's luminance over the SDR one's, by the SDR
picture's sRGB-encoded tone; the curve is the median of the 139 from the main camera:

| tone | 0.05 | 0.15 | 0.25 | 0.35 | 0.45 | 0.55 | 0.65 | 0.75 | 0.85 | 0.95 |
|---|---|---|---|---|---|---|---|---|---|---|
| stops | 0.026 | 0.148 | 0.257 | 0.382 | 0.475 | 0.525 | 0.574 | 0.643 | 0.783 | 0.978 |

One fixed curve predicts a photo left out of its fit within 0.18 stops on average. An iPhone
therefore lifts midtones too, not only highlights.

There was no scene photographed by a camera in RAW and by an iPhone side by side, so how a
camera's RAW and an iPhone's photo of one scene compare is not measured.

## Three looks, judged by eye

Eight RAWs were rendered as SDR (a), with Core Image's own HDR of the RAW, which adds light only
above white (b), and with the curve above, taking the decoder's highlights where they are
brighter (c). The owner of the product chose c on an HDR display as the best in every scene.
An earlier form of c multiplied the curve onto the decoder's highlights and overshot; taking the
brighter of the two does not.

## What the decoders do

- `CIRAWFilter` at `extendedDynamicRangeAmount` 1 gives the same picture as at 0 below two
  fifths of white (99th percentile under 0.7 of 255), at 0 and +1 EV. Above it the SDR picture is
  a compressed form of it.
- A change of the amount develops again from the sensor: 690–940 ms at 2,560 pixels for each of
  the two on four RAWs under RAW9, whatever the context caches. A filter asked again at the
  same amount answers in 25–35 ms, so a live edit keeps one filter for each.
  On a camera RAW each then took 39–49 ms a slider move, and one filter switched between the
  two took about 330 ms each time.
- Core Image decodes a gain map HEIC to HDR at 2,560 pixels in 125–210 ms;
  `kCGImageSourceDecodeToHDR` takes 685–990 ms.
- Decoding a whole HEIC to HDR to make a half-size map of it peaks at 135–180 MB for 12 MP and
  490–577 MB for 48 MP. Reading its gain map alone and applying it to the SDR picture already
  decoded (`CIImage.applyingGainMap`) peaks at 90 and 134 MB, 24–31 of them the SDR decode, in
  half the time or less. The two agree to 0.003–0.023 stops at the median over blocks of 16
  pixels, and to 0.07–0.25 at the 99th percentile. Pixel by pixel they differ more, so what is
  left is probably how each scales an edge; that was not isolated. Core Image knows the headroom
  of a map read alone only in the ISO form; a file with Apple's form alone, an older iPhone's,
  is decoded whole.
- Whether a file is HDR is in its header: its auxiliary images by
  `CGImageSourceCopyProperties`, or its color space. 0.5–4 ms; asking Core Image for the HDR
  picture's headroom takes about 190 ms.

## What a layer shows

An IOSurface of ten bits a channel in PQ (`kCVPixelFormatType_ARGB2101010LEPacked`) renders in
about 6 ms at 2,560 pixels, reads back within 1 %, and takes the memory of an 8-bit one; half
float takes twice that. `CALayer.preferredDynamicRange` is `.standard` unless set.

## Writing the maps

The ISO map reads back exactly: headroom 4.6, each gain within 0.01. Apple's map alone is read
only when the picture also carries Apple's maker notes 33 and 48, from which the headroom is
read, and its share of the headroom is sRGB encoded.
