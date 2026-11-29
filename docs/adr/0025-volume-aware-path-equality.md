# 0025. Volume-Aware Path Equality

- Status: accepted
- Date: 2026-08-20 (amended 2026-08-21: normalization is not a capability)

## Context and problem

Filesystem paths remain Otos's asset identity, but raw SQLite/string equality
treated PRIVATE/... and private/... as different on a case-insensitive volume.
The same defect existed in scan reconciliation, import destination occupancy,
and cross-source reservations.

## Decision drivers

- One owner of path equality for every caller (ARC-056).
- The filesystem stays authoritative; no durable generated identity (ADR 0008).
- One path has exactly one comparison key; two keys for one path is the failure to rule out.
- An unknown fact is never recorded as a guessed one.
- Overlay and import provenance survive a respelling.

## Considered options

### One volume-aware key owner with a stored derived key (chosen)

- Good: one comparison rule for catalog reconciliation, import planning and reorganization;
  catalog rows keep their physical spelling.
- Bad: the schema gains a probed case-sensitivity column, derived-key columns and indexes.
- Failure modes: an inconclusive probe compares case-insensitively, which can only merge two
  names, never split one.

### SQLite NOCASE

- Good: no derived-key column.
- Bad: ASCII-only.
- Failure modes: non-ASCII names that differ only by case compare as different.

### Unconditional lowercasing

- Good: one rule for every volume.
- Bad: destroys case-sensitive-volume distinctions.
- Failure modes: two distinct files on a case-sensitive volume collapse into one asset.

### Content hashing as identity

- Good: equality independent of spelling.
- Bad: contradicts ADR 0008 identity.
- Failure modes: a durable generated identity that the filesystem does not hold.

### Unicode normalization as a per-volume capability

- Good: none the ADR records beyond modelling a volume difference.
- Bad: measurement found no per-volume variation to probe.
- Failure modes: two keys for one path, as when two disagreeing "unknown" values keyed the same
  accented filename two ways.

## Decision

FilesystemNamespaceSemantics.nameKey(relativePath:capabilities:) is the single
owner of path equality. A root stores its probed case-sensitivity — the one
namespace fact Otos probes per volume. Catalog rows retain their physical/display
spelling
in relative_path and store a derived relative_path_key for equality lookup. The
same owner is used by catalog reconciliation, import namespace/reservation
planning, and reorganization planning.

Unicode normalization is *not* a per-volume capability and nameKey always
decomposes. A comparison key has one requirement — both sides normalize the same
way — so the form is arbitrary and consistency is everything. Modelling it per
volume created the possibility of two keys for one path, and that possibility
shipped: two disagreeing "unknown" values keyed the same accented filename two
ways. Measurement found no per-volume variation to probe either; see
docs/research/2026-08-21-volume-normalization-is-not-a-capability.md.

An inconclusive probe reports unknown rather than recording a guessed
case-insensitive as a fact, and persists as NULL so isKnown survives a round
trip. Unknown compares case-insensitively, which can only merge two names, never
split one.

A respelling updates the existing catalog row in place; it is not a deletion.
Migration collisions keep, in order, an imported row, an enriched row, then the
lexicographically first spelling. SQLite NOCASE, unconditional lowercasing, and
content hashing are rejected because they are ASCII-only, destroy
case-sensitive-volume distinctions, or contradict ADR 0008 identity.

## Consequences

The schema gains a probed case-sensitivity column and derived-key columns plus
indexes; migration v19 drops the normalization column v17 added. Overlay and
import provenance survive a respelling. Unknown/detached roots use the shared
case-insensitive fallback until probed. The filesystem remains authoritative and
no durable generated identity is introduced.

## Confirmation

ARC-056 is validated by tests in `OtosTests/CatalogStoreTests.swift`,
`OtosTests/CatalogStoreSchemaMigrationTests.swift`,
`OtosTests/MediaTransferPlannerTests.swift` and
`OtosTests/LibraryReorganizationRunnerTests.swift`; the key rules themselves are exercised by
`OtosTests/FilesystemNamespaceSemanticsTests.swift`. Review rule: a path comparison that does
not go through the name-key owner contradicts this ADR.

## Retirement proof

Retired only if paths stop being asset identity (a superseding ADR to ADR 0008), or if a
measured volume shows a normalization or case behavior that one stored case-sensitivity fact
cannot describe.

## Reversal plan

A schema migration that drops the derived-key columns, their indexes and the probed
case-sensitivity column, with every caller back on raw string equality, which reintroduces the
case-only duplicate this ADR fixes. ARC-056 changes with it.
