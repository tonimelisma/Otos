# 0050. The Info pane shows everything Otos holds, and looks up one thing

- Status: accepted
- Date: 2026-11-11

## Context and problem

The Info pane (APP-041, DES-088) showed four facts: capture date, pixel size, kind and
file size. It read only the grid's hot asset row, though the catalog keeps far more for
each item: the library's whole metadata record (camera, lens, serial number, location,
video duration, frame rate and codec, every timestamp role), confirmed faces, companions,
the import an item arrived in, and its edit. The one fact photographers expect most, the
exposure, MediaMetadata did not read at all.

On 2026-11-11 the pane was too empty. It now holds everything Otos knows, organized by
Apple's HIG and the CRAP design principles, following the edit sidebar's patterns, with
what the library lacked added first. The survey behind the layout compared Photos'
Info window (date, then a camera block with the exposure line, then a map), Preview's
inspector (General plus folding Exif, GPS and IPTC sections), Lightroom desktop's Info
panel and Lightroom Classic's Metadata panel.

### MECE Decision Scope

This ADR owns: what the Info pane shows, which owner reads it, the place-name lookup, and
how scene labels are named in the Mac's language.
It references but does not own: the inspector column and its two panes (APP-041,
DES-088, DES-092); what MediaMetadata reports and how it is stored (ADR 0039); the
primary location and Places (ADR 0040); confirmed faces (ADR 0047); how search reads scene labels and text (ADR 0048).

## Decision drivers

- Every fact Otos already holds is shown; a fact it lacks reads `Unknown`, and a failed read
  is never shown as a missing fact.
- The pane never reads the original's bytes, so a cloud original is never materialized for
  it; MediaMetadata owns facts read from bytes (ADR 0039).
- No new overlay with its own lifecycle for a fact that can be looked up for the one item
  on screen.
- A wrong name is a wrong fact: only labels, text and translations that pass a test are
  shown.

## Considered options

Where the exposure is read:

### MediaMetadata reports `exposure`, stored with the metadata record (chosen)

- Good: one owner of facts read from bytes; existing rows get it through
  `MetadataRefresher`, from local bytes only.
- Bad: an item enriched before MediaMetadata 0.9.4 shows `Unknown` exposure until its local
  bytes are re-read.
- Failure modes: a cloud-only original keeps `Unknown` until it is local.

### Reading exposure in Otos with Image I/O

- Good: no library release needed.
- Bad: it reads the original's bytes for a pane and re-derives a fact the library owns
  (ADR 0039).
- Failure modes: showing the pane materializes cloud originals.

How the place name is found:

### Looked up for the item on screen with `MKReverseGeocodingRequest` (chosen)

- Good: no overlay, no re-lookup policy and no backfill; names come in the Mac's language.
- Bad: the lookup sends the coordinate to Apple, one per located photo browsed with Info
  open.
- Failure modes: MapKit throttles lookups; a throttled or failed one reads `Unknown` and
  logs `op=photo.info.place phase=lookupFailed`.

### Storing place names as overlay

- Good: a name is shown without a lookup.
- Bad: a stored name is overlay with a lifecycle, a re-lookup policy when the location
  changes, and a backfill of the whole library against a rate-limited service. Looking up
  the one item on screen needs none of that.
- Failure modes: a stored name goes stale when the location changes.

### `CLGeocoder`

- Good: none the ADR records beyond being the older reverse-geocoding API.
- Bad: deprecated in macOS 26 in favour of `MKReverseGeocodingRequest`.
- Failure modes: none recorded beyond depending on a deprecated API.

How the exposure is laid out:

### Exposure rows in a folding section, like the Edit pane (chosen)

- Good: rows keep their place between items of one kind (DES-053), and each fact has one
  row.
- Bad: the exposure takes a section's rows rather than one line.
- Failure modes: none beyond a value reading `Unknown`.

### An exposure summary strip above the sections, as Photos draws

- Good: the exposure at a glance, as in Photos.
- Bad: its five values would repeat the Exposure rows.
- Failure modes: a strip of unknowns has no honest empty state.

Which text is shown:

### The accurate level's lines at full confidence (chosen)

- Good: the lines a person reads as the photo's text, without a phone screenshot's status
  bar.
- Bad: the text is read after every embedding is made, so labels often arrive first.
- Failure modes: a reading still owed reads `Not Checked Yet`.

### Showing the fast level's text, or cutting it by confidence

- Good: faster to read.
- Bad: it reports only 0.3 and 0.5 and misreads texture at both
  (`docs/research/2026-11-12-text-and-labels-in-the-info-pane.md` §1).
- Failure modes: no cut separates real lines from noise.

Which labels are shown:

### The labels that pass Vision's high-precision test (chosen)

- Good: Vision's own high-precision test keeps about five, and they are right.
- Bad: needs the shipped `SceneLabelHierarchy.tsv` to leave out a label that only repeats
  a more specific one.
- Failure modes: an ancestor seen in its own right stays beside its descendant.

### Showing every label search's gate reads

- Good: every label search can match.
- Bad: about 18 a photo from 0.05 confidence, with echoes (a horse beside a wagon at 0.08).
- Failure modes: wrong labels shown as facts.

How labels are named in the Mac's language:

### A shipped table of names checked by search's own test (chosen)

- Good: names read once, off the main actor, and work on a Mac without the language's
  Translation pack.
- Bad: Translation still got some wrong as captions (Finnish "omena", apple, for pear).
- Failure modes: a name that fails the check reads in English.

### Translating label names while browsing

- Good: no table to ship.
- Bad: a photo's few labels took seconds under load.
- Failure modes: a Mac without the language's pack could not name them at all.

### Checking a translated name by SigLIP reading it

- Good: uses the search model Otos already runs.
- Bad: its Finnish is too weak.
- Failure modes: it rejected "ihmiset" (people) and "aikuinen" (adult), the commonest
  labels.

Where photos are found by their text:

### The search field (chosen)

- Good: one way to find photos by their text.
- Bad: none recorded.
- Failure modes: none recorded.

### A sidebar row for photos with text

- Good: a fixed place to browse photos with text.
- Bad: finding photos by their text is the search field's.
- Failure modes: two ways to one search.

## Decision

- **Exposure belongs to the library.** MediaMetadata 0.9.4 reports `exposure` — shutter
  time as the camera wrote it, f-number, ISO sensitivity, compensation, focal length and
  its 35 mm equivalent, flash, program, metering and white balance — and raised
  `extractionRevision(for:)` for every family that reads Exif. Otos stores it as reported
  (`ExposureRecord` in the metadata record's JSON), puts it back into the library's
  `Exposure` to show it, and gets it for existing rows through `MetadataRefresher`, from
  local bytes only.
- **The pane reads everything Otos already holds, in one refresh.**
  `CatalogWindowViewModel.refreshPhotoInfo` reads, off the main actor and together: the
  asset row, the metadata record, the overlay (`CatalogStore.photoInfoOverlay`: confirmed
  names, companions, import batch, edited), the tile detail (kind, upright size), and the
  original's locality from `MaterializationCoordinator`. Nothing reads the original's
  bytes. Any read that throws fails the whole refresh, so a failure is never shown as a
  missing fact. `PhotoInfo.make` is the one place the pane's strings are made.
- **Layout follows the Edit pane.** Sections Camera, Exposure (a still) or Video (a
  movie), People, Location and File, each under a hairline with a folding heading, fold
  state remembered per person. Which sections show depends only on the kind, so rows keep
  their place between items of one kind (DES-053); a fact the catalog lacks reads
  `Unknown`, and with no single item every value reads `—`.
- **The place name is looked up, not stored.** For a located item the pane asks MapKit's
  `MKReverseGeocodingRequest` for the coordinate's city and region, in the Mac's language,
  and shows it when it arrives. The lookup sends the coordinate to Apple; the map above the
  rows fetches Apple Maps tiles. A new target cancels the lookup in flight, a failure is
  logged (`op=photo.info.place phase=lookupFailed`) and leaves `Unknown`. Places stays
  without place names (ADR 0040).

- **In This Photo shows what search recognised** (2026-11-12: everything Otos identified
  in the image, text only with confidence, in the Mac's language, a label click searches,
  no sidebar row for text). Between People and Location, the section holds:
  - the scene labels that pass Vision's high-precision test, stored with the search
    embedding (ADR 0048), most confident first, without a label that only repeats a more
    specific one: Vision names every ancestor with a label ("Machine, Vehicle, Automobile")
    and publishes no taxonomy, so its scores' own hierarchy is shipped
    (`SceneLabelHierarchy.tsv`, derived once from the stored scene readings of a reference
    library), and an ancestor is left out when a shown descendant scores within 0.05 of it.
    An ancestor seen in its own right scores well above (an automobile at 0.52 beside its
    licence plate at 0.34) and stays; leaving out every ancestor would have shown a car as
    "License plate" (`docs/research/2026-11-19-info-labels-and-text.md`). Each name once (every language names some
    pairs of labels alike: Finnish "koira" for dog and canine), each a small bordered button
    that searches for the label itself (`searchForLabel`): its English name read as English,
    with no language to recognise and no facts, so a chip finds its own label whatever the
    Mac's language and whether its Translation pack is installed; the field shows the chip's
    name. A chip is never wider than the pane; a long name truncates;
  - under `Text`, the lines a person reads as the photo's text (`SearchTextReading.shown`),
    selectable: those at full confidence, each once, without a phone screenshot's status bar
    (a picture labelled `screenshot` of a phone's portrait proportions loses the lines ending in
    its top 5%, where every phone measured holds its clock and battery). A description is told
    the same lines.
  `CatalogStore.photoInfoOverlay` reads both from the current readings only, so a reading
  still owed reads `Not Checked Yet` and a new thumbnail or preview hides the old one. The
  text is read after every embedding is made, so labels often arrive first: then the labels
  show over `Text` · `Not Checked Yet`, and `Nothing Recognized` is said only when both
  readings are made and found nothing (a movie has no text reading). A thumbnail or preview
  that does not decode is no reading: nothing is stored for it, and it stays `Not Checked
  Yet` rather than being shown as read and empty. While
  the pane shows an item, each announcement of new readings from search's index re-reads
  this section alone for it (`startRecognizedRefresh`), so a photo read while it is shown
  fills in without reselecting it and the place lookup is not restarted. Each Info read rings
  the same newest-wins doorbell as it lands: an announcement made while that read was in
  flight re-read the item shown before it, and the read lands with what it saw before the
  reading, so one more re-read is what covers it (ADR 0032 rule 2).
- **Label names ship with Otos.** Vision names its labels in English only. Otos ships
  `SceneLabelNames.tsv`: each label in each language Apple Translation offers, translated as a
  photo's caption ("Photo: pool") and kept only when it reads back into English as the same
  label by search's own test (`SearchLabelVocabulary`, cosine 0.95). Translation still got
  some wrong as captions (Finnish "omena", apple, for pear), and a wrong name is a wrong fact;
  a name that fails reads in English. `SceneLabelNames` (an actor) reads the table once, off
  the main actor, and names a photo's labels in `Locale.current`'s language, the one place
  names use.

## Consequences

- Moving search's text reading to the accurate level and storing confident labels (ADR 0048)
  makes every embedding and text reading owed once: about 25 minutes of embedding and 30 of
  text reading on the reference library, in the background, during which In This Photo reads
  `Not Checked Yet` for photos not yet re-read.

- An item enriched before MediaMetadata 0.9.4 shows `Unknown` exposure until its local
  bytes are re-read; a cloud-only original keeps it until it is local, as every parser fix
  does.
- Browsing located photos with Info open sends one coordinate per photo to Apple. MapKit
  throttles lookups; a throttled one reads `Unknown`.

## Confirmation

- APP-041 (the Info pane) is validated by `OtosTests/PhotoInfoTests.swift`,
  `OtosTests/InThisPhotoRefreshTests.swift`, `OtosTests/SceneLabelNamesTests.swift`,
  `OtosTests/SearchReadingTests.swift`,
  `OtosTests/CatalogWindowViewModelDetailReadFailureTests.swift`,
  `OtosTests/CatalogWindowViewModelLoupeZoomTests.swift`,
  `OtosTests/MaterializationCoordinatorTests.swift`, `OtosTests/MediaEnricherTests.swift`,
  `OtosTests/PeopleStateTests.swift` and `OtosTests/PeopleViewModelTests.swift`.
- DES-088 in `docs/design/design-system.md` holds the layout.
- Review rule: the pane never reads an original's bytes and never stores a place name; a
  change that does contradicts this ADR.

## Retirement proof

Retired only by a superseding ADR that shows a fact the pane needs cannot come from what Otos
holds or one lookup for the item on screen (for example place names wanted where no item is
on screen, as Places would need), or that MapKit's reverse geocoding is no longer
available.

## Reversal plan

To store place names instead, add an overlay column with its lifecycle, a re-lookup on a
changed location and a backfill, and drop the lookup from `refreshPhotoInfo`. To drop In This
Photo, remove its section from `PhotoInfo.make` and its re-read on new readings, and ship no
`SceneLabelNames.tsv` or `SceneLabelHierarchy.tsv`; search keeps its readings (ADR 0048).
Each is one change to the pane and its tests, with APP-041 and DES-088 updated.
