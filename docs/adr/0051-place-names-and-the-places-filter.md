# 0051. Place names, named once per map cell, and the Places filter

- Status: accepted
- Date: 2026-11-12

## Context and problem

The browser's filter offered people and places nowhere (2026-11-12). It gains a Places
filter of country and town in the same filter popover as the file types
and People. The catalog holds each item's primary location as coordinates (ADR 0039,
ADR 0040) and no place names: the Info pane looks one item's name up when it shows it
(ADR 0050), and nothing else in Otos names a place.

A filter needs every located item's country and town at once, before the user asks. A
family library holds tens of thousands of located photos, but far fewer places: photos
cluster where people live and travel.

MapKit (macOS 26 and later) names a coordinate through `MKReverseGeocodingRequest`, whose
`MKAddressRepresentations` give the country (`regionName`), the town (`cityName`) and the
town with the context that tells it from another of the same name (`cityWithContext`,
`Springfield, IL`). It names no state or province on its own, and it throttles an app that
asks too often (`MKError.loadingThrottled`). `CLGeocoder`, which named the administrative
area, is deprecated.

### MECE Decision Scope

This ADR owns: how place names are read, stored and kept current, and what the Places filter
narrows by. It references but does not own: the primary location (ADR 0039); Places and the
map (ADR 0040); the Info pane's one-item lookup (ADR 0050); the filter popover and the query
descriptor (APP-013, ADR 0011); the owner-state rules the reader follows (ADR 0032).

## Decision drivers

- A filter needs every located item's country and town at once, before the user asks.
- Few requests: Maps throttles an app that asks too often, and a library holds far fewer
  places than located photos.
- No photo's own coordinate leaves the Mac for the filter.
- Only an answer is stored (ADR 0032 rule 4); a failure never replaces a stored name.
- No new third-party dependency without a need for one (ADR 0001).

## Considered options

How places are named:

### Name each 0.02° cell of the map once, through `MKReverseGeocodingRequest` (chosen)

- Good: cells ask a few thousand times at most and send no photo's coordinate; names come
  in the Mac's language.
- Bad: a cell is a town's scale, so a photo near a town's edge may be named by the
  neighbour; a library's first naming may take minutes while Maps throttles.
- Failure modes: until a cell is named its photos match no place; a cell Maps keeps failing
  on is asked again every pass, no more often than the backoff allows.

### Naming each photo

- Good: every photo named for its own coordinate, with no edge effect.
- Bad: one request per located photo, tens of thousands for a library, and every photo's
  exact coordinate sent to Apple.
- Failure modes: throttled for hours.

### Smaller cells (0.01°)

- Good: fewer photos named by a neighbouring town.
- Bad: four times the requests for names that differ only at town edges.
- Failure modes: longer throttling for little difference.

### `CLGeocoder` for a region level

- Good: it named the administrative area, a level between country and town.
- Bad: deprecated in macOS 26.
- Failure modes: none recorded beyond depending on a deprecated API.

### An offline gazetteer bundled with Otos

- Good: no network and no throttling.
- Bad: a dependency of hundreds of megabytes and its own staleness, for names Maps already
  gives in the user's language (CLAUDE.md requires an ADR for any third-party dependency;
  none is justified here).
- Failure modes: stale names.

What the filter narrows by:

### Country and town names (chosen)

- Good: answers "photos from Finland" in every scope.
- Bad: a name is per language, so a language change names every cell again.
- Failure modes: a place held in the old language leaves the filter once those names are
  forgotten.

### Filtering on the map's area instead of names

- Good: no names to read or store.
- Bad: that is what Places' map already does; the filter answers "photos from Finland" in
  every scope, which an area cannot.
- Failure modes: none recorded beyond not answering the question.

How a held place meets a new language:

### The held place is released when its language's names are forgotten (chosen)

- Good: the catalog stores a cell's names and their language, nothing else, and the
  popover, the grid and the saved browser place drop the places together.
- Bad: nothing carries `Finland` to `Suomi`.
- Failure modes: a held place leaves the filter after a language change
  (`op=filter.places phase=released`).

### Storing Maps's region code

- Good: it would carry a country across languages.
- Bad: not a town, which Maps names per language with no identity; a second identity for
  half the filter.
- Failure modes: a held filter keeps its country but loses its towns.

## Decision

- **A cell of the map is named once.** The map is cut into cells 0.02° on a side, about
  2.2 km north to south (`PlaceCell`). Every located item's cell is generated by SQLite from
  its stored coordinate (`asset_metadata.place_cell_latitude` / `place_cell_longitude`,
  virtual columns written without SQLite's math functions, and indexed), and every item in a
  cell shares its names. The top row and the easternmost column hold the north pole and the
  180th meridian, so every cell's center is a valid coordinate. A cell is a town's scale: a
  photo near a town's edge may be named by the neighbour.
- **Index-driven reads.** The unnamed cells are read from the place-cell index in its own
  order, a page at a time after the last cell read; the filter's options from the named
  cells, through the index to their located rows, then each row's scope by its key. Neither
  computes a cell per row nor walks the unlocated rows (plans held by
  `CatalogStoreQueryPlanTests`).
- **Maps is sent the cell, never the photo.** `PlaceNameReader` asks Apple Maps for the
  cell's center, so no photo's own coordinate leaves the Mac for the filter.
- **Country and town.** The names stored are the country (`regionName`) and the town with
  its context (`cityWithContext(.short)`, else `cityName`). The filter is two levels,
  country ▸ town; MapKit names no region on its own, and the deprecated `CLGeocoder` is not
  used.
- **One language at a time.** A cell's names carry the language they are in
  (`PlaceNameLanguage`: the Mac's language and script, never its region, so a change of
  region alone asks nothing again; Maps is still sent the Mac's full locale). The catalog
  keeps one language's names: a drain in a new language first forgets every other
  language's, then names every cell again. So the filter never offers one place under two
  names with split counts, and a place held in the filter under its old name matches
  nothing and keeps its row (below) until the user clears it, rather than matching a
  dwindling share of its photos. Names stored before the key was a language carry a full
  locale (`en_US`); migration v45 converts each with `PlaceNameLanguage` itself, so an
  upgrade asks Maps for nothing it already holds in the Mac's language.
- **Only an answer is stored (ADR 0032 rule 4).** `MKReverseGeocodingRequest` documents no
  list of the errors it throws. A cell is stored with no names only when Maps's answer means
  there are none: `MKError.placemarkNotFound`, a result with no map item, or a coordinate
  the request refuses. Every other outcome — `loadingThrottled`, `serverFailure`, `unknown`,
  `decodingFailed`, a network error, a cancellation — is a failure: nothing is stored, it is
  logged with its domain and code, and the pass ends. The reader arms its backoff
  (`time: backoff`, 2 s doubling to 5 min, back to 2 s once a cell is named) and names it as
  its wake (ADR 0032 rule 8), so while Maps is out it is quiet until the backoff rather than a
  pass that runs as long as Maps does; until then a pass asks Maps nothing and leaves what it
  owes owed. The wake goes on with the walk after the cell that failed, and a walk that left
  cells unnamed starts over at its end, so a failed cell is asked again without holding back
  the cells after it. A failure never replaces a stored name.
- **One owner, one loop.** `PlaceNameReader` (an actor) drains unnamed cells in pages,
  woken by the Store's change notifications (ADR 0032 rule 3).
- **The filter.** `MediaFilter.places` is a `PlaceFilter`: countries and towns by their
  names, with the one language those names are in. A photo matches when its cell is named
  one of them in that language. Checking a country includes all of it; unchecking one town
  of a checked country narrows it to the rest. The popover offers the countries and towns
  named for the located items in the scope of the sidebar row the window shows, as it
  offers file types (`CatalogStore.filterOptionTally(for:)`, 2026-11-13): a library
  never offers a town only a card holds, so no choice matches nothing. A row's leaves (an
  area or a stack under Places, a person under People, a group under Duplicates) keep the
  row's filter (APP-013) and are offered the row's choices, so a leaf never loses a choice
  it holds. Places are offered only while the catalog holds names in exactly one language
  (`CatalogFilterOptions.placeNameLanguage`). Each is most items first (counted in the same read), since the
  places a library holds most of are the ones filtered by; a tie goes in the locale's order.
  Every place the filter holds has a row (`CatalogFilterOptions.countries(holding:)`): a
  held town under its country after the towns named, a held country nothing names after the
  countries named — a filter never holds a value the user cannot see.
- **A held place and a new language.** The catalog stores a cell's names and their
  language, nothing else — no country code, no place ID — so nothing carries `Finland` to
  `Suomi`. A held place filter lives only while the catalog holds names in its language:
  Projection resolves the descriptor with the languages `place_cell` holds
  (`MediaFilter.keepingPlaces(namedIn:)` in `CatalogWindowPolicy.resolvedDescriptor`), the
  window adopts the resolved descriptor with the state it answers, and the places leave the
  popover, the grid and the saved browser place together (`op=filter.places
  phase=released`). Storing Maps's region code would carry a country across languages but
  not a town, which Maps names per language with no identity; it was rejected as a second
  identity for half the filter.
- **Not in the catalog of media.** Place names are derived, rebuildable overlay in
  Application Support (ADR 0008): nothing is written to media files.

## Consequences

- **Network:** naming a library sends Apple Maps one request per cell, in the background,
  from when the reader starts; a library's first naming may take minutes while Maps
  throttles. Until a cell is named, its photos match no place.
- **Language:** changing the Mac's language names every cell again; until a cell is named
  in the new language, its photos match no place, and a place the filter held in the old
  language leaves it once those names are forgotten. A region change alone names nothing.
- **Failures:** a cell Maps keeps failing on is asked again every pass, no more often than
  the backoff allows; it never blocks the cells after it.
- **Precision:** a photo within about a kilometre of a town's edge may carry the
  neighbouring town's name.

## Confirmation

- ENR-030 (place names) is validated by `OtosTests/PlaceNamesTests.swift`,
  `OtosTests/FilterOptionsReadTests.swift` and `OtosTests/CatalogStoreQueryPlanTests.swift`,
  which holds the index-driven read plans.
- APP-013 (the filter) is validated by `OtosTests/CatalogFilterOptionsTests.swift`,
  `OtosTests/PlaceNamesTests.swift` and the ViewModel and People suites it tags.
- The reader's backoff carries `time: backoff`, checked by `script/time-guard.sh`
  (ADR 0033).
- Review rule: Maps is sent a cell's center, never a photo's coordinate.

## Retirement proof

Retired only by a superseding ADR that shows a better source of names (for example a MapKit
API that names a place with a stable identity across languages, or a region level), or that
the cell's scale names too many photos by the wrong town, measured on a real library.

## Reversal plan

Drop `PlaceNameReader`, the `place_cell` table and the generated place-cell columns of
`asset_metadata` with their index in a schema migration, and `MediaFilter.places` with the
popover's Places section; retire ENR-030 and the places parts of APP-013. A saved browser
place that holds places then resolves without them. Names are rebuildable overlay, so
nothing the user made is lost.
