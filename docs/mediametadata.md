# MediaMetadata

The byte parser under `MediaMetadata/`, a Swift package of its own inside this repository
([ADR 0079](adr/0079-mediametadata-lives-in-the-repository.md)): intent, the boundary with Otos,
its public model, parser architecture, fixture policy and guardrails, then how the reader is
used. Its decisions are ADRs 0080–0084; the behavior it promises is the MM rows of
[requirements.md](requirements.md); the rules for working on it are in
`.claude/rules/media.md`. Otos's side of the boundary, what it stores and when it pays for
bytes, is [ADR 0039](adr/0039-mediametadata-boundary.md).

## Product Intent

The package answers one question:

> Given these bytes, what metadata claims can we prove are present, where is each
> claim stored, and how should a caller reason about it?

Typical consumers need metadata for chronology, sorting, duplicate diagnostics,
and audit logs. The package does not decode, thumbnail, transcode, or perform
digital asset management.

Otos is its one consumer. The package still reads only what the bytes prove and decides
nothing about the product, which is what makes its facts safe to store and its parsers
testable on any machine. Source-timestamp correctness matters more than broad tag novelty.

The core design is intentionally not shaped by ImageIO or AVFoundation. The
package model starts from file bytes, container structure, metadata evidence, and
explicit provenance.

## Non-Goals

- Decode pixels, video frames, or audio samples.
- Generate thumbnails.
- Transcode or rewrite media.
- Become a universal forensic inspector.
- Decide consumer policy such as which timestamp is trusted for library-path
  naming.
- Depend on AppKit, SwiftUI, ImageIO, AVFoundation, or platform APIs in the core
  target.

## Consumer Boundary

The Non-Goals above say what the package will not do. This section says how to decide,
for a capability nobody has classified yet, which side of the line it falls on.

**The package owns: "what do these bytes say, and what did it cost to find out?"**
Container indexes, where metadata lives, tag semantics, timestamp expression (UTC offset,
precision, floating versus absolute), format identity, embedded-resource *locations*,
byte-range accounting, and the definitive-versus-transient outcome. Every one of these is
derivable from bytes alone. None of them needs to know who is asking.

**The consumer owns: "which of those claims do I trust, and what did the bytes cost me?"**
Which timestamp wins for a given purpose, any derivation from other facts, dedupe and
identity, transport lifecycle, sessions, retries, deadlines, concurrency, thread policy,
cache sizing, and persistence schema.

**The seam is:** a byte range in, bytes out, plus an honest failure channel. Anything that
needs more than that from the consumer is probably consumer policy in disguise.

### The rule

> A fact of the bytes belongs here; what Otos does with it belongs in Otos.

When Otos needs a fact a file records, the reader learns to report it, in the same pull
request that stores and uses it, with its family's `extractionRevision(for:)` raised. Which
fact wins for a purpose, when a re-read is worth a download, and what the product shows stay
in Otos (ADR 0039). This rule has teeth in both directions: it keeps product policy out of
the parsers, and it keeps byte-parsing out of OtosKit
([ADR 0079](adr/0079-mediametadata-lives-in-the-repository.md)).

### Two worked examples

**Caching is the package's, sizing is the consumer's.** A parse may issue many small reads
inside one region — measured at 138 reads over 1.5 KB for HEIF. That pattern is the
package's own, so mitigating it is the package's job, and it does so on both levels: an
internal buffer collapses a parse into one or two reads of whatever source it was given,
and `CachingByteSource` is offered for consumers whose transport wants a larger chunk than
the internal one. But the *chunk size* depends on transport latency the package cannot see,
so that is a parameter the consumer supplies.

Owning the mechanism and not the number is the correct split. Refusing the mechanism, on the
grounds that sizing is a transport concern, would make every remote consumer reinvent a buffer
for a read pattern they did not choose ([ADR 0084](adr/0084-mechanism-here-policy-in-the-consumer.md)). `ReadCost`
reports both counts so the split stays honest: what the parsers asked for, and what the
source was actually made to do.

**Embedded previews are located here and decoded there.** Finding a RAW file's embedded
JPEG means walking the IFD chain — squarely this package's competence, and duplicated in
every consumer that has to do it alone. But "generate thumbnails" and "decode pixels" are
Non-Goals, and decoding would drag in a graphics framework. So the package reports a
*descriptor* — byte offset, length, declared dimensions, encoding — and the consumer reads
that range through its own transport and decodes with whatever it likes. Both Non-Goals
hold, the dependency rule holds, and the container knowledge lives where it belongs.

### The dependency rule that keeps this honest

([ADR 0080](adr/0080-foundation-only-core.md))

The core target imports `Foundation` and nothing else. That is true today — every source
file, no exceptions — and it is what makes the package usable on Linux, in a CLI, in a
server, and in tests without a display. It is also the constraint that forces the right
answer whenever a "just use the system framework for this one case" shortcut appears: if a
capability cannot be expressed in `Foundation` over bytes, it is almost certainly the
consumer's half of the seam.

## Package Shape

A small SwiftPM package with a single runtime parser target:

- `MediaMetadata`: platform-neutral parsers, byte readers, normalized models,
  diagnostics, and format detection.

## First-Principles Constraints

The package rejects framework-shaped shortcuts:

- Do not model metadata as one flattened properties dictionary.
- Do not use Apple key names as the canonical schema.
- Do not treat framework-detected format as truth.
- Do not collapse a timestamp expression into a bare `Date`.
- Do not interpret a missing framework value as proof that the file lacks the tag.
- Do not read system timezone or locale from core parsing code.
- Do not select one "best" timestamp while discarding the candidates that explain
  the choice. Selections are purpose-named (a wall clock for naming, an instant for
  ordering), report the role they chose, and sit beside every named field.

The central abstraction is evidence. Normalized metadata is derived from
evidence, not substituted for it. This evidence model is **internal**: the public
contract is a fixed, fully typed field set derived from it
([ADR 0081](adr/0081-evidence-first-model-typed-public-projection.md)).

## Public Model Principles

The library does all byte-parsing and returns a fixed, strongly-typed field set.
Callers never see raw metadata strings, JSON, or a candidate list. Each
capture/creation timestamp is exposed as its own named, typed field.

The library is also opinionated where its format knowledge is the hard part, and
it is explicit about it. "Which date is best" has no single answer — *what local
time was this taken* (naming, days and timeline order) and *what instant was this
taken* (comparison across zones) differ on the same file — so there is no `bestDate`. There are two purpose-named
selections, `captureWallClock` and `captureInstant`, each returning the role it
chose, with its precedence published as a constant. They are the Resolver layer
below: a default a consumer can take or ignore, never the only source of truth.
The same rule applies to geometry: the library knows that EXIF orientations 5–8
turn the picture a quarter, so it reports the display size rather than leaving
every consumer to rediscover that.

Public top-level shape (`Sources/MediaMetadata/MediaMetadataResult.swift`):

```swift
public struct MediaMetadataResult {
    let outcome: ReadOutcome          // .parsed / .unsupported (definitive) | .readFailure (transient)
    let format: MediaFormat           // family, kind, fileType (incl. camera RAW, from bytes), extension, brand
    let timestamps: CaptureTimestamps // one named CaptureTime? per source, typed Role keys, + captureWallClock / captureInstant
    let locations: CaptureLocations   // one named GeoLocation? per source, typed Source keys — no order, no best-pick
    let camera: Camera?               // device identity only: make/model/lens/serial (text); nil when the file names none
    let geometry: PixelGeometry?      // stored pixel size + Orientation (Exif, HEIF irot/imir, or track matrix) + display size
    let video: VideoInfo?             // durationSeconds, frameRate, VideoCodec
    let exposure: Exposure?           // a still's Exif exposure: shutter (as written), ƒ, ISO, EV, focal length, flash, program, metering, white balance
    let continuousShootingFrame: Int? // a camera burst frame's number in its sequence (Sony MakerNote drive mode), nil for a single shot
}
```

`MediaMetadataReader.extractionRevision(for:)` is kept per container family and
rises when re-reading the same bytes would report anything different — a corrected
value or a newly reported field — so a consumer that persists results can find rows a
re-read may improve instead of writing a migration per parser fix or per new field. A
new field moves it because a stored row cannot tell "the file has none" from "the
parser did not look". It is per family because the consumer pays for a re-read in
transport, not CPU: a single global number would make every JPEG look stale for a HEIF
fix, and for a cloud library a re-read is a download. The library reports when a re-read
would help, and the consumer decides when it is worth the bytes.

`MediaFormat.fileType` names the type from the bytes (an ISO brand, RAW evidence in
a TIFF's IFD0), never from the extension; `MediaFileType(fileExtension:)` is the
separate, explicitly name-based answer for a file nothing has read. RAW
classification reads nothing beyond what a parse already reads — real ARWs keep
their raw SubIFD just past the first 128 KB, and following it would cost a
transport round trip per file.

- `ReadOutcome` is the definitive-vs-transient signal: `.parsed`/`.unsupported`
  are definitive (`isDefinitive == true` — record and stop); `.readFailure` is
  transient (`shouldRetry == true` — the bytes could not be read).
- `CaptureTime` carries calendar fields, an optional `utcOffsetSeconds`, an
  absolute `instant` when computable, and a `precision`
  (`localWithOffset` / `localFloating` / `absolute`) — expression and meaning
  preserved separately, never collapsed to a bare `Date`
  ([ADR 0082](adr/0082-timestamp-expression-apart-from-instants.md)). Every emitted
  `CaptureTime` has complete `year`…`second` components. Use
  `captureLocalComponents` for capture-local naming; it returns `nil` for
  `absolute` so UTC wall clocks cannot be mistaken for local capture time.
- `VideoCodec` is an enum (`h264`, `hevc`, `proRes`, …) with an `.other(fourCC:)`
  fallback so the open-ended codec set stays lossless yet typed. `identifier` is a
  stable, round-trippable string for storage.
- `VideoInfo.logEncoding` is a camera log clip's `LogCurve` and, when recorded, its
  `LogGamut`: the only way to know a log clip, since codec colour tags define no log curve.
  The first video track's sample entry is walked past its 78-byte visual header for Apple's
  `logs` box (Core Media's `LogTransferFunction`); Sony's NRTM XML gives
  `CaptureGammaEquation`/`CaptureColorPrimaries`. The sample entry wins. Both raw values are
  kept as findings; an unknown identifier reports `nil`. A gamut-only variant (Apple Log 2,
  F-Log2 C) is its curve with that gamut.
- `VideoInfo.hdrTransfer` is PQ or HLG as the file's own colour tags name it (ITU-T H.273
  transfer characteristics 16 and 18): the first video track's `colr`, else the codec's
  parameter sets (`hvcC` and `avcC` sequence parameter sets, `vpcC`), which is where a file
  without `colr` records it and what a decoder goes by. `VideoInfo.dolbyVisionProfile` is the
  profile of `dvcC`, `dvvC` or `dvwC`. A video whose colour tags name PQ or HLG reports no log
  encoding from Sony's XML: that XML is the camera's account of the recording, and a re-encode
  that keeps it leaves it stale.
- `MediaMetadataResult.stillHDR` (`StillHDR`) is how a still holds light above white: a gain
  map, or a picture encoded in HLG or PQ. Each form is read where it is recorded, as findings
  that `StillHDREvidence` turns into one answer, a gain map winning. A JPEG's segments are
  walked once (`JPEGSegments`) for its Exif, the ISO 21496-1 segment, `hdrgm:Version` in its
  XMP and its Multi-Picture index; Apple's gain map is an image later in the file, so those
  are read only for a picture whose Apple maker notes hold an HDR headroom.
- `VideoInfo.exposure` (`VideoExposure`) is a summary of per-frame exposure. A `meta`
  track's sample table (`stsz`, `stsc`, `stco`/`co64`) is recorded, not read, during the walk;
  when the track ends, at most `exposureSampleLimit` samples (64 by default; the consumer's
  cost policy, ADR 0084) spread evenly through it are located first (the
  tables are in `moov`) and then read (the samples are in `mdat`), so a one-region read buffer
  fetches each region once. An `rtmd` sample is SMPTE RDD 18 KLV after a maker header whose
  first two bytes give its length; tags are read only from the Lens Unit and Camera Unit sets
  that define them, from the sample's first 4 KiB. A `mebx` sample entry's `keys` box maps local
  key IDs to keys and data types. The internal evidence keeps every frame read and the
  clip-level keys; the public projection takes medians, computing EV100 per frame first.
- `PixelGeometry` reports the **stored** raster size (how Exif, HEIF `ispe` and a
  track header all record it) plus `Orientation`. For PNG, WebP and GIF the container
  header (`IHDR`, `VP8X`/`VP8 `/`VP8L`, the logical screen) is the size source and wins
  over Exif dimensions, which are inherited from whatever the file was made from; `displayPixelWidth/Height` apply
  the quarter-turn rule. A movie's orientation comes from its track matrix, and only
  an exact rotation/mirror is translated — a scale or skew reports `nil`.
- `MediaFormat.Kind` is decided structurally: a video track makes a movie, a
  primary image item or image-sequence track makes a still, and anything else (a
  sound-only file among them) is unknown: the reader names no sound kind (MED-004).
  The family alone cannot say — ISO BMFF is an MP4 and an AVIF.

The internal evidence graph still exists and is the source of truth for the typed
projection. It is reachable in-process via `MediaMetadataReader.extract(url:)`
(internal, exercised by tests) and is **not** part of the public surface:

- `ParsedMetadata`: detected format, evidence findings, normalized candidates,
  diagnostics, parser provenance, raw video facts, and read metrics.
- `MetadataFinding`: namespace, key, raw value, parser, container path, and byte
  range when known.
- `CaptureTimestampCandidate`: original text, parsed `Date`, offset, authority,
  and source evidence IDs.
- `CaptureLocationCandidate`, `CameraMetadata`, `MetadataDiagnostic`,
  `ParserProvenance`, `MediaMetadataReadMetrics`.

The internal model never hides the candidate list; the public projection buckets
each candidate into its named field. Within a role, a local-authority candidate
(`localWithOffset` / `localWithoutOffset`) is preferred over a UTC-anchored
`absoluteInstant` so an absolute epoch cannot shadow capture-local evidence.

## Parser Architecture

Parser layers, deliberately boring:

1. `ByteSource`: safe random-access reads over file handles and in-memory data.
2. `FormatProbe`: magic-byte and container-structure detection.
3. `ContainerParser`: TIFF, JPEG, PNG, WebP, GIF, ISO BMFF, RIFF, Matroska later.
   RIFF is dispatched by form type: `AVI ` to the RIFF parser, `WEBP` to the WebP parser,
   any other (WAV among them) to none, one mapping shared by `identify` and a full parse.
   No sound format is read (MED-004). PNG `eXIf` and WebP
   `EXIF` hold a TIFF structure and are read by the TIFF parser at that offset, as a
   JPEG's APP1 is.
4. `MetadataInterpreter`: EXIF, GPS, XMP, QuickTime keys/user data.
5. `Normalizer`: raw findings to typed timestamp/location/camera candidates while
   preserving provenance.
6. `Resolver`: optional ranking helpers for consumers that want a default
   ordering, but never the only source of truth.

Every parser fails closed. Invalid offsets, oversized counts, truncated files,
and unknown atom/box/tag types produce partial metadata plus diagnostics, not
crashes.

## Golden Fixtures

Golden fixture records are used only in development and tests, never at runtime.
Golden records validate selected package behavior; they do not shape the runtime
architecture.

For each real fixture:

- Store the media file only when licensing, size, and privacy allow it.
- Store a generated metadata record with the command captured outside package
  runtime code.
- Store an ordered golden record for fields where ordering or repeated groups
  matter.
- Compare normalized package output against a selected fixture subset, not every
  observable field.
- Keep fixture provenance: source device, app/camera model, acquisition date,
  privacy review, and why the fixture exists.

The canonical corpus contains 17 media files. Byte-identical imports are
deduplicated before test wiring. Fourteen files are committed; three public
DJI/GoPro samples are downloaded from recorded sources and verified by size and
SHA-256. The golden test checks every file that is present and skips an
absent downloaded sample with a warning, and fails on an absent committed file,
so CI checks the committed files.
CI must not acquire the corpus implicitly.

ExifTool evidence is stored in both grouped numeric JSON and ordered group/tag
form. Generation fixes locale and timezone, records the tool version and exact
arguments, and must be deterministic. A separate reviewed semantic manifest
maps only relevant evidence into `FormatIdentity`, findings, timestamp and
location candidates, `CameraMetadata`, diagnostics, provenance, and bounded
read expectations. Regenerating raw ExifTool output never silently rewrites the
semantic contract.

Synthetic fixtures cover malformed data, edge offsets, conflicting tags, and
small examples that would be hard to obtain from real cameras.

## Engineering Guardrails

- No unbounded reads of large RAW/video files.
- No parser force unwraps.
- Cap metadata payload sizes.
- Cap recursion/nesting.
- Check integer overflow before offset arithmetic.
- Keep unknown tags in raw output when cheap.
- Prefer partial success with diagnostics over throwing away a whole file.
- Make parser performance visible with timings, read operation counts, unique
  bytes read, file-size coverage, highest byte offset touched, and an explicit
  whole-file-read flag so scans can prove metadata parsing is not reading media
  payload bytes unnecessarily. Parser implementations batch contiguous metadata
  table reads (such as TIFF IFD entries), skip payload bytes for metadata keys
  or frames the consumer does not consume, and stop walking a container once the
  parser has found decisive timestamp/location evidence for chronology.
- Keep fixtures small unless a real camera sample is necessary.
- Require tests for every promoted timestamp authority.
- Runtime timestamp selection must use package evidence or filesystem mtime
  authority only.
- **Swift 6 language mode.** The package is value types and synchronous parsing, so strict
  concurrency costs nothing here — and it makes the execution contract compiler-checked for
  consumers rather than a convention stated in prose.
- **The core target imports `Foundation` and nothing else.** No graphics,
  media, or UI framework; no third-party dependency. This is the constraint
  that keeps the package usable on Linux, in a CLI, on a server, and in tests
  without a display — and the one that forces the right answer whenever a
  "just use the system framework for this one case" shortcut appears. See
  Consumer Boundary.
- **Parsing must not depend on read granularity.** A source may satisfy reads
  a byte at a time or in oversized chunks; results must be byte-identical
  either way. Every parser family carries a test that proves it.
- **A failure must never be reported as definitive.** A read that could not be
  satisfied for reasons outside the file's own structure is `.readFailure`,
  never `.parsed` with empty fields. Consumers cache definitive answers, so
  misreporting a transport failure corrupts durable state
  ([ADR 0083](adr/0083-definitive-versus-transient-outcomes.md)).

## Using the Reader

### Reading from somewhere that is not a file

`read(url:)` is a convenience over `read(source:filenameHint:)`. Bytes that have no
file URL — a camera object reachable only over MTP, a zip member, an HTTP range
reader, an in-memory buffer — go through the source entry point instead.

```swift
let result = MediaMetadataReader.read(source: myByteSource, filenameHint: "DSC00001.arw")
print(result.readCost.readOperationCount, result.readCost.uniqueBytesRead)
```

Implementing `MediaByteSource` is three members, but one of them carries the contract
that matters:

```swift
public protocol MediaByteSource {
    var size: UInt64 { get }
    func data(offset: UInt64, length: Int) throws -> Data?
    func close()
}
```

A read has **three** outcomes, and conflating two of them is the mistake this shape
exists to prevent:

| Situation | Result |
| --- | --- |
| Fully in-bounds range, every byte delivered | `Data` of exactly `length` |
| Range extends past `size` | `nil` |
| Fully in-bounds range that did not deliver `length` bytes | `throw` |

`nil` means *the file ends there* — a structural fact a parser expects and handles.
Throwing means *the transport could not answer* — and anything thrown makes the result
`.readFailure`, so a caller retries instead of recording "this file has no capture
date" about a file nobody managed to read. Consumers cache definitive answers, so
getting this wrong writes a wrong answer that is never revisited.

#### Execution contract

- Parsing is **synchronous**, and a source **may block the calling thread** for as long
  as the transport takes. Run parses off the main thread, and off any actor whose own
  progress the read depends on.
- A source is **confined to a single `read(source:)` call**. It must not escape that
  call, be stored beyond it, or be used concurrently. That confinement is what lets a
  conformance hold non-`Sendable` transport state without an unsafe escape hatch.

#### Making remote reads affordable

A parse is directed but fine-grained: it reads a container's index, then reads individual
fields inside it. Measured on a 991-file corpus, that is 138 reads totalling 1,533 bytes
inside a single 100 KB region for HEIF, and 21 reads for 1,155 bytes inside 44 KB for TIFF.

**The package now buffers that internally**, so those collapse into one or two reads of your
source without you doing anything. `readCost` reports both numbers:

```swift
result.readCost.readOperationCount   // what the parsers asked for
result.readCost.transportReadCount   // what your source was actually asked to do
```

A large gap means the buffering is working. A ratio near 1 on a remote source means the
container's metadata is genuinely far apart, and that is the case for adding a second,
larger buffer sized to your own round-trip cost:

```swift
let cached = CachingByteSource(wrapping: mySlowSource, chunkSize: 128 * 1024)
let result = MediaMetadataReader.read(source: cached, filenameHint: name)
```

The chunk size is yours — it depends on latency and per-request overhead this package
cannot see. Local files need none of this; the internal buffer plus the page cache already
make them cheap.

#### Embedded previews

RAW containers declare where their embedded JPEG lives. The package reports *where*, and
never the bytes:

```swift
if let preview = result.previews.first {   // largest first
    // fetch preview.byteOffset ..< +preview.byteLength through your own transport,
    // then decode it with whatever you like.
}
```

Previews are ordered **largest first by byte length**, because declared dimensions are
often absent — Sony's ARW omits them in exactly the directories that carry previews, so
`pixelWidth`/`pixelHeight` are frequently nil. **Do not require them**: pick by
`byteLength` and let the decode tell you the real size.

The range is bounds-checked but its bytes are **not** read to verify it. Doing so cost two
extra round trips per RAW file over MTP — ~130 s across a 991-item card — to prove
something you establish for free the moment you decode. A descriptor that does not decode
is a case you already handle.

Decoding is deliberately not offered: "generate thumbnails" and "decode pixels" are
non-goals, and doing either would mean linking a graphics framework.

This matters most where ImageIO cannot help: it refuses a truncated RAW outright, so a
consumer holding only a prefix of an ARW has no way to reach the preview without this.
HEIF needs nothing here — ImageIO parses a HEIF prefix happily.

#### Identifying without parsing

```swift
let format = MediaMetadataReader.identify(source: source, filenameHint: name)
```

One read of at most 12 bytes. Useful for triaging a directory of unknown files, and for
confirming a transport returned the file you asked for before spending a parse on it.

### Quick Start

```swift
import Foundation
import MediaMetadata

let result = MediaMetadataReader.read(url: url)

// Definitive vs transient. Record `.parsed`/`.unsupported` and move on;
// `.readFailure` means the bytes could not be read — safe to retry.
switch result.outcome {
case .parsed, .unsupported:
    print("definitive:", result.outcome.isDefinitive) // true
case .readFailure:
    print("retry:", result.outcome.shouldRetry)        // true
}

// Detected container family (.tiff, .jpeg, .heif, .png, .webp, .gif, .isoBMFF,
// .riffAVI, .unknown) and what it holds — decided from structure, so an AVIF is an
// .image and an MP4 is a .video even though both are ISO BMFF.
print(result.format.family, result.format.kind, result.format.brand ?? "")

// The file type a person would name — from the bytes, so a Sony RAW is .arw though
// its family is .tiff, and a QuickTime movie is .mov whatever its extension says.
// Before anything has read a file, MediaFileType(fileExtension:) labels it by name,
// folding spellings together (jpg/jpe/jpeg → .jpeg, heic/heif/hif → .heif).
if let type = result.format.fileType {
    print(type.displayName, result.format.isCameraRaw) // "ARW true"
}

// The two dates most callers want, each for its own purpose, with the role it came
// from. There is no single "best date": the local time a photo was taken (to name,
// folder, day and order it in a timeline) and the instant it was taken (to compare it
// across time zones or deduplicate it) are different questions.
if let wall = result.timestamps.captureWallClock,
   let local = wall.time.captureLocalComponents {
    print("taken", local.year, local.month, local.day, "per", wall.role) // e.g. .original
}
if let moment = result.timestamps.captureInstant, let instant = moment.time.instant {
    print("compare by", instant, "per", moment.role) // instant is always set on this selection
}

// Every capture/creation date is also its own strongly typed field, keyed by a
// stable Role for callers with their own policy. Each CaptureTime carries calendar fields, an optional
// UTC offset, an absolute `instant` when one can be computed, and a `precision`.
// Use `captureLocalComponents` for capture-local naming; it is nil for absolute
// (UTC-anchored) timestamps so they cannot be mistaken for local wall clock.
if let original = result.timestamps.original {
    print(original.year, original.month, original.day, original.hour, original.minute, original.second)
    print(original.utcOffsetSeconds ?? -1, original.instant ?? .distantPast, original.precision)
    if let local = original.captureLocalComponents {
        print(local.year, local.month, local.day, local.hour, local.minute, local.second)
    }
}
if let gps = result.timestamps.gps {
    print(gps.instant ?? .distantPast) // UTC-anchored; captureLocalComponents is nil
}
// Other named fields: digitized, tiffDateTime, containerCreation, quickTimeCreation,
// quickTimeLocation, quickTimeContentCreate, riffRecording.
for (role, time) in result.timestamps.entries { print(role.rawValue, time.precision) }
let myOrder: [CaptureTimestamps.Role] = [.digitized, .original]
let mine = myOrder.lazy.compactMap { result.timestamps[$0] }.first
// Stored the entries? Put them back and ask the library's own selections again.
let restored = CaptureTimestamps(entries: result.timestamps.entries)
let sameInstant = restored.captureInstant

// Each capture location is its own named field by source — no array, no order,
// no single "best" pick. Pick the source you trust, or scan `entries`.
if let exif = result.locations.exifGPS {
    print(exif.latitude, exif.longitude, exif.altitudeMeters ?? 0)
}
if let quickTime = result.locations.quickTime { print(quickTime.latitude, quickTime.longitude) }
for (source, location) in result.locations.entries { print(source, location.latitude) }

// Device identity — nil when the file names no device.
if let camera = result.camera {
    print(camera.make ?? "", camera.model ?? "", camera.lensModel ?? "")
}

// How a still was exposed, from its Exif — nil when the file records none of it. A shutter
// time keeps the fraction the camera wrote, so 1/250 stays 1/250.
if let exposure = result.exposure {
    if let time = exposure.exposureTime { print("\(time.numerator)/\(time.denominator) s") }
    print(exposure.fNumber ?? 0, exposure.isoSensitivity ?? 0, exposure.focalLengthMillimeters ?? 0)
    print(exposure.exposureBiasEV ?? 0, exposure.flash?.fired ?? false, exposure.program as Any)
}

// Size and orientation, for stills and movies. pixelWidth/Height are the stored
// raster; the display size has already had the quarter-turn rule applied, so a
// portrait iPhone photo (or video) lays out as portrait.
if let geometry = result.geometry {
    print(geometry.pixelWidth ?? 0, geometry.pixelHeight ?? 0, geometry.orientation ?? Orientation.up)
    print(geometry.displayPixelWidth ?? 0, geometry.displayPixelHeight ?? 0)
}

// Live Photos: a still and its motion movie report the same Apple content identifier.
if let identifier = result.contentIdentifier { print(identifier) }

// Two frames shot within one second: EXIF's SubSec digits, as written, tell them apart,
// and every frame of one iPhone burst shares Apple's burst identifier.
if let fraction = result.timestamps.original?.fractionalSecondDigits { print(fraction) } // "387"
if let burst = result.burstIdentifier { print(burst) }

// One shutter press: an iPhone original and every copy Photos rendered from it (an edit, a
// Portrait's depth effect) report the same Apple capture request identifier (MakerNote 0x0020).
if let press = result.captureRequestIdentifier { print(press) }

// A camera's burst: a Sony frame shot in continuous drive reports its number in the
// sequence, 1 for the first frame. nil for a single shot or a bracket.
if let frame = result.continuousShootingFrame { print(frame) } // 3

// The clockwise turn that levels the picture as displayed, from an iPhone back camera's
// gravity reading at capture. nil for front-camera pictures, whose mirroring the file does
// not record, and for a camera pointed near straight up or down.
if let turn = result.levelingTurnDegrees { print(turn) } // -15.8

// Video specifics.
if let video = result.video {
    print(video.durationSeconds ?? 0, video.frameRate ?? 0, video.codec?.identifier ?? "") // "hevc"
    // A camera log clip's curve and gamut, when the camera recorded them.
    if let log = video.logEncoding { print(log.curve.identifier, log.gamut?.identifier ?? "") } // "sLog3" "sGamut3Cine"
    // How the camera exposed it, from its per-frame timed metadata: medians over the frames read.
    if let exposure = video.exposure {
        print(exposure.exposureValue100 ?? .nan, exposure.sceneIlluminanceLux ?? .nan) // -0.76 nan (a Sony night clip)
    }
}

// Persisting results? Store the revision of the row's family beside it. A lower stored
// number means a re-read *may* now give a different answer — not that one is due: re-read
// when the bytes are cheap to reach (a local file), and remember that re-reading a cloud
// placeholder or a remote file means downloading it.
print(MediaMetadataReader.extractionRevision(for: result.format.family))
```

Every call returns a complete, fully typed result — the library performs all
byte-parsing itself and never throws, never hands back raw metadata strings or
JSON. When a file cannot be read the result is `.readFailure` (retry); when its
signature is not handled it is `.unsupported` (definitive); otherwise it is
`.parsed` with the typed fields populated.

## Supported Formats

| Format | Detection | Timestamps | Location | Camera | Video | Notes |
|---|---|---|---|---|---|---|
| TIFF / RAW | ✅ | ✅ | ✅ | ✅ | — | EXIF date, GPS, camera, lens, exposure, orientation, dimensions, embedded previews; DNG, CR2, ARW, NEF, PEF, SRW recognised from IFD0 |
| CR3 | ✅ | — | — | — | — | Recognised from its `crx ` brand as a still; metadata not yet parsed |
| RAF, ORF, RW2 | ✅ | — | — | — | — | Recognised from their signature as stills; reported `.unsupported` |
| JPEG (EXIF) | ✅ | ✅ | ✅ | ✅ | — | APP1 EXIF segment, exposure included; Apple MakerNote content, burst and capture request identifiers, gravity at capture; the mark of a still Otos converted from a RAW (TIFF Software); a gain map (ISO 21496-1 segment, `hdrgm:Version`, Apple's auxiliary image) |
| HEIF / AVIF | ✅ | ✅ | ✅ | ✅ | — | Embedded EXIF item, exposure included; orientation from `irot`/`imir`; stored size from `ispe`; Apple MakerNote content, burst and capture request identifiers, gravity at capture; the mark of a still Otos converted from a RAW (TIFF Software); HDR (gain map item or auxiliary image, HLG or PQ primary item) |
| PNG | ✅ | ✅ | ✅ | ✅ | — | Size from `IHDR`; HLG or PQ from `cICP`; Exif from an `eXIf` chunk before `IDAT` (one after it is not read: the specification forbids it, and reaching it means walking the image data) |
| WebP | ✅ | ✅ | ✅ | ✅ | — | Size from the `VP8X` canvas or the `VP8 `/`VP8L` bitstream header; Exif from the `EXIF` chunk |
| GIF | ✅ | — | — | — | — | Logical screen size; GIF has no standard capture date |
| ISO BMFF (MP4 / MOV) | ✅ | ✅ | ✅ | ✅ | ✅ | QuickTime metadata, GoPro GPMF, Sony NRTM; duration, frame rate, codec, HDR transfer function and Dolby Vision profile, log encoding (Apple `logs`, Sony NRTM), exposure (Sony `rtmd`, Apple `mebx` and camera keys); rotation from the track matrix; `com.apple.quicktime.content.identifier` |
| RIFF AVI | ✅ | ✅ | — | — | ✅ | `LIST.INFO` `ICRD` / `IDIT`; `avih`/`strh` duration, frame rate, codec |
| Matroska, XMP | — | — | — | — | — | Not yet implemented |

## Design Philosophy

MediaMetadata answers one question:

> Given these bytes, what metadata claims can we prove are present, where is
> each claim stored, and how should a caller reason about it?

The library rejects framework-shaped shortcuts. Internally it builds a full
evidence graph — every finding with its byte range, provenance, and the candidate
list behind each value — and derives the public typed field set from it. Callers
consume only that typed field set: each timestamp is its own named, strongly typed
field, and timestamp expression is preserved separately from absolute instants.
Where format knowledge is what makes a choice right — which dates are capture
clocks, what orientation does to dimensions — the library makes it, names the
purpose, and shows its working (the chosen role) rather than hiding the evidence.

For the full architecture, product intent, parser design, fixture policy, and
engineering guardrails, see [docs/architecture.md](docs/architecture.md).
