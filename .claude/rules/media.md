---
paths:
  - "OtosKit/**/*.swift"
  - "OtosTests/**/*.swift"
  - "MediaMetadata/**"
---

# Reading media bytes, and MediaMetadata

## Byte reads never accidentally download

Most media lives in cloud-synced folders as possibly-dataless placeholders, whose name,
size, dates and type read without downloading. Reading the bytes downloads the file, so
byte-reading work must never *accidentally* materialize a file:
- A reader asks `MaterializationCoordinator` where the original is (`locality(of:)`:
  local, fetchable or unreachable).
- It fetches through `ensureLocal`.
- It re-checks the `FileMaterialization` detector immediately before reading.

The scanner reads only filesystem facts. `EnrichmentCoordinator` owns deliberate
background materialization, which may go as far as the whole library. Otos frees nothing
it downloads but a RAW fetched to be converted, through `MaterializationCoordinator.evict`
(ADR 0096), and downloads never take a volume below the 5 GB floor (`FreeSpaceFloor`,
ADR 0027). See ADR 0008 and ADR 0009.

## MediaMetadata is ours, and lives here

MediaMetadata is Otos's own byte parser, a Swift package under `MediaMetadata/` (ADR 0079);
its design is `docs/mediametadata.md`, its behavior the MM rows of `docs/requirements.md`.

- **The library owns** every fact read from a file's bytes, and every rule about what that
  fact means:
  - format family and kind;
  - orientation and display geometry;
  - timestamp roles, and which one names or orders a file;
  - location sources;
  - codec identity;
  - `extractionRevision`.
- **Otos owns:**
  - persistence;
  - when to pay for bytes (never downloading for a parser fix);
  - the catalog's projections;
  - product policy such as no audio;
  - the platform decode facts it renders with.
- **Never build into OtosKit what belongs in the library**: no re-derived parsing rule, no
  copy of a library enum, no per-fix migration. When Otos needs a fact the bytes hold, the
  reader learns it in the same pull request that stores and uses it.
- **Store what the library reports, as reported,** with its family's
  `extractionRevision(for:)` at the read. `MetadataRefresher` re-reads older records from
  local bytes only.

## Working in `MediaMetadata/`

- Its sources import Foundation and nothing else (ADR 0080,
  `script/guard-mediametadata-foundation-only.sh`): no ImageIO, AVFoundation or other
  platform framework, no third-party dependency. If a capability cannot be expressed in
  Foundation over bytes, it belongs in OtosKit.
- Evidence first (ADR 0081): never collapse raw metadata into a flattened dictionary. The
  public result is a fixed, typed field set: every date its own named field, no raw strings,
  no `bestDate`; purpose-named selections (`captureWallClock`, `captureInstant`) report the
  role they chose and never replace the fields they choose from.
- Timestamp expression stays apart from instants (ADR 0082): never a bare `Date`, never the
  system time zone or locale in parsing code.
- A failure is never definitive (ADR 0083): a transport failure is `.readFailure`, never
  `.parsed` with empty fields. Parsers fail closed: cap reads, recursion and payload sizes,
  check integer overflow before offset arithmetic, return partial results with diagnostics,
  never crash. Results never depend on read granularity. The bytes decide a format, never an
  extension or a framework.
- Raise `MediaMetadataReader.extractionRevision(for:)` for each family whose reported values
  change for the same bytes, or that newly reports a field, and add a row to its table, in the
  same pull request; never for a family the change does not touch (ADR 0084).
- The instrumentation is the library's own: `readCost` (timings, parser and transport read
  counts, unique bytes, highest offset, whole-file flag) and diagnostics on every partial
  result. A parser change reports read counts before and after.
- Tests are XCTest, one per promoted timestamp authority and per parser path, tagged
  `// Validates: MM-NNN` above the test; every parser family has a read-granularity test and a
  malformed-input test. Prefer synthetic fixtures; a real camera sample needs provenance,
  rights and a privacy review in `MediaMetadata/Tests/Fixtures/README.md`.
- Run them with `swift test --package-path MediaMetadata` (any machine with Swift, a cloud
  session included) or `script/check.sh --only MediaMetadataTests/<Suite>` on a Mac.
