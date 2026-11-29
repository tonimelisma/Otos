# 0007. Catalog Ordering And Value Materialization

- Status: superseded by [ADR 0010](0010-store-owned-query-catalog-and-identity-grid.md) for
  current order execution and value materialization
- Date: 2026-06-30

## Context and problem

This ADR records the pre-ADR-0010 ordering decision and the evidence that removed
the projection order cache. ADR 0010 now owns current order execution and value
materialization: `CatalogStore` returns ordered IDs from SQLite (v71 removed the
persisted `sort_key`, which no order read), while Projection and the UI no longer receive a full asset value map.

This ADR originally decided to cache the globally ordered `[MediaAssetID]` in the
projection and reuse it whenever direct identity validation proved membership was
unchanged, and to materialize a scoped value map so changes outside the selected
scope stayed equality-suppressed. That decision assumed re-sorting was expensive.

Measurement overturned the assumption. With the precomputed per-asset sort key
(`MediaSortKey`, ARC-037), sorting 25k assets dropped from ~500 ms of localized
collation to ~140 ms of plain key comparison, and a real-library trace showed the
order cache's O(n) membership validation (~56 ms) and the scoped-map rebuild
(~68 ms) cost more per publication than the cheap re-sort they were avoiding. The
reuse machinery had become a net cost.

### MECE Decision Scope

This ADR owns:

- where catalog identity sorting occurs
- whether the projection caches order or re-sorts each publication
- how the grid receives asset values (scoped copy versus shared full map)

It references but does not own:

- SQLite and scan reconciliation: ADR 0002
- UI ownership: ADR 0004
- coalesced publication and availability: ADR 0005
- descriptor query ownership and generated best values: ADR 0011
- collection rendering and diffable application: ADR 0006
- the precomputed sort key itself: ARC-037

User sort modes, metadata ordering, and selection of individual media assets are
outside this decision. Scan-time media eligibility is owned by ADR 0002.

## Decision drivers

- Measured cost per publication, not assumed cost: the cheap re-sort set the bar.
- The grid reads only a few visible entries, so a whole-map copy per publication is waste.
- Less machinery: no cache whose validation costs more than what it saves.

## Considered options

### Sort every publication by the precomputed key (chosen, now superseded by ADR 0010)

- Good: no order cache and no membership validation; a plain key comparison of ~140 ms at
  25k.
- Bad: still a full sort in Projection on every publication, which ADR 0010 moves into
  Store-owned SQLite queries.
- Failure modes: sort cost grows with the library; ADR 0010 answers that with indexed reads.

### Cache order and validate membership (the previous decision)

- Good: avoids re-sorting on detail, selection, availability, and activity changes.
- Bad: the O(n) `allSatisfy` membership validation measured ~56 ms at 25k, more than the
  cheap re-sort it guarded; the cache became a net cost once the sort was cheap.
- Failure modes: spending more time validating a cache than re-sorting would take.

### Materialize a scoped value map

- Good: a detail change in an unselected library stays equality-suppressed.
- Bad: a per-publication O(n) dictionary copy (~68 ms at 25k) for a property the grid
  reads only a few visible entries from.
- Failure modes: copying the whole scoped map every publication to render a screenful.

### Maintain an incremental sorted order

- Good: avoids even the cheap full re-sort on scan growth.
- Bad: more machinery than a precomputed key; at 25k the full re-sort is already
  ~140 ms and rare after no-op-scan suppression.
- Failure modes: merge bugs on delete or same-path replacement. Deferred unless a
  trace at much larger scale proves the full re-sort is a bottleneck.

## Decision

Before ADR 0010, `CatalogProjection` was the sorting owner and sorted current ids
on every publication by comparing each asset's precomputed `sortKey`. There was no
order cache and no membership-validation step.

ADR 0010 supersedes the materialization half of that decision. The current grid
receives ordered IDs and a scalar detail-refresh generation only. It faults visible
details through the Store-backed detail reader instead of receiving
`CatalogMediaGridState.assetsByID`.

## Consequences

- ADR 0010 keeps the useful part: persisted precomputed sort keys.
- Projection no longer performs full asset sorting or carries a full value map.
- Projection diagnostics now report Store ordered-ID query timing and scalar
  detail-refresh generation changes.

### Living Documentation Impact

- ARC-022 rewritten to the sort-every-publication, full-map contract.
- `CatalogProjection` file guide and comments updated.
- `CatalogMediaGridState` comment updated (full map, not scoped).
- The precomputed sort key this decision depends on is `MediaSortKey` (ARC-037).

## Confirmation

- Projection tests cover first sort, detail change keeping order, insertion,
  deletion, same-count replacement, availability/scope filtering, and the full-map
  contract.
- `script/verify.sh` supplies the full local gate.
- Today the superseding contract is what is checked: ARC-022 (`CatalogProjectionOrderingTests`,
  `CatalogQueryGatewayTests`, `CatalogStoreQueryPlanTests`, `OrderReadDifferentialTests`) and
  ARC-037 (`MediaSortKeyTests`, `CatalogStoreQueryPlanTests`).

## Retirement proof

Removed in the implementing increment: `cachedOrderedAssetIDs` and its validation,
the scoped-map helper, the `assetOrderCacheHit` / `assetOrderSorted` /
`assetMembershipChanged` / `membershipUs` / `scopedBuildUs` diagnostic fields, the
matching unified-log `op=` boundaries, and the tests that asserted
cache-hit reuse. ARC-022 is rewritten. Git history owns the prior cache decision.

The decision is already retired by ADR 0010; nothing further has to be shown.

## Reversal plan

None: superseded by ADR 0010; reverting means reverting ADR 0010.
