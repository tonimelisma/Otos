# 0079. MediaMetadata lives in the repository, a package of its own

- Status: accepted
- Date: 2026-12-06

## Context and problem

MediaMetadata, the byte parser behind every fact Otos reads from a file (ADR 0039), was a Swift
package in a repository of its own, which Otos took by version through Swift Package Manager.
Otos is its only consumer. A fact Otos needed meant a change there, a release, and a version
bump here, three pull requests and two CI systems for one behavior, and nothing in this
repository showed how the parser worked or where to change it. The owner decided on 2026-12-06
that every line of Otos's code lives in this repository, with MediaMetadata moved in and
modularized as fits, so it is always clear where an improvement is made. Serves MM-001 and
MM-048.

## Decision drivers

- One repository, one pull request, one CI run for a change that crosses the parser and the app.
- The boundary ADR 0039 draws stays: the library owns what bytes mean; Otos owns persistence,
  cost and product policy.
- The parser keeps building and testing on Linux, so a session with no Xcode verifies a parser
  change in full.
- One docs system, one requirements registry, one review bar.

## Considered options

### A local Swift package under `MediaMetadata/` (chosen)

- Good: the module boundary stays a compiler boundary (`import MediaMetadata`, `public` API);
  `swift test --package-path MediaMetadata` runs it on Linux in about a minute; Xcode builds
  it from the folder, so a change lands in the same commit as the app code that uses it.
- Bad: a second `Package.swift` beside the Xcode project.
- Failure modes: a source in the package that imports a platform framework would stop the Linux
  build; `script/guard-mediametadata-foundation-only.sh` fails first.

### Keep the separate repository

- Good: no move.
- Bad: three pull requests per fact; the parser's code and docs are out of sight here.
- Failure modes: a parser fix released and never taken by Otos.

### Fold the sources into OtosKit

- Good: one target.
- Bad: the boundary becomes a convention; OtosKit's Apple frameworks become reachable from
  parser code; nothing builds the parser on Linux.
- Failure modes: an ImageIO shortcut in a parser, unnoticed.

### A framework target in `Otos.xcodeproj`

- Good: no `Package.swift`.
- Bad: Xcode only, so no Linux build or test.
- Failure modes: as folding into OtosKit, for the Linux half.

## Decision

- **Where it lives.** `MediaMetadata/` holds the package: `Package.swift`,
  `Sources/MediaMetadata/`, `Tests/MediaMetadataTests/` and the real-media corpus in
  `Tests/Fixtures/` with its provenance record. The Xcode project references it as a local
  package; there is no version to bump and nothing to release. Its sources import Foundation
  alone (ADR 0080, MM-001), checked by `script/guard-mediametadata-foundation-only.sh`.
- **How it is verified.** CI's MediaMetadata (Linux) job runs `swift test --package-path
  MediaMetadata` in a Swift container; `script/test.sh` runs the same suite on macOS with
  the Xcode toolchain, in a full run and in CI's last shard (`script/check.sh --only
  MediaMetadataTests/<Suite>` runs one suite). It is the package's own `swift test`, not part
  of the app's scheme: xcodebuild builds a referenced package's products for the app but
  refuses to run its test targets from the app's scheme. Any change under `MediaMetadata/`
  takes the full tier. Otos's lint, format, time and Sendable gates cover it.
- **How it is documented.** Its requirements are the MM rows of `docs/requirements.md`; its
  decisions are ADRs 0080–0084, moved as written; its design is `docs/mediametadata.md`; the
  rules for working on it are `.claude/rules/media.md`. Its tests stay XCTest.
- **What ADR 0039 still says.** The library owns every fact read from bytes and what it means,
  and its `extractionRevision(for:)` per family; Otos owns persistence, when to pay for bytes and
  product policy. A fact Otos needs is added to the library in the same pull request that uses
  it, with its family's revision raised. ADR 0084's test that a change be justifiable to a
  second consumer is retired: the library serves Otos alone, and the boundary is kept for what
  it buys Otos, a parser that reads only bytes and decides nothing about the product.
- **Its platforms.** macOS at the app's deployment target, and Linux for CI.

## Consequences

- One pull request changes a parser and the catalog that stores its fact.
- The library's GitHub repository holds history only; its open issue moved to this one.

## Implementation notes

Moved from MediaMetadata at its 0.9.13 tag (`f67af1f`), sources unchanged but for Otos's
formatter and the lint errors it found. The package's own scripts became
`script/guard-mediametadata-foundation-only.sh` (its import guard),
`script/mediametadata-fixtures-check.sh`, `script/mediametadata-fixtures-bootstrap.sh` and
`script/mediametadata-fixture-goldens.swift`; its CI, release and process scripts are replaced
by Otos's.
