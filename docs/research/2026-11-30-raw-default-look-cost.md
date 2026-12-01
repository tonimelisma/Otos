# A RAW's default look: where Apple's Auto is read, and what it costs

Date: 2026-11-30. Measurements for ADR 0073 (tracking issue #37, the default look increment).
Question: Apple's Auto as a RAW's look under the sliders must be one look in the grid, the loupe
and an export. Where is it read, and what does drawing it add to a RAW's render?

Labels: **[measured]** on the development Mac (M1 Pro, 16 GB, macOS 27), with other sessions'
builds running; each timing carries the 1-minute load average it was taken at.

## Result

- **[measured]** RAW9 develops a reference ARW in 0.7–1.0 s whether at 512 px or at 2560 px
  (8 RAWs of a reference set of 31, load 2–4): a development of its own for the reading costs about
  as much as the render.
- **[measured]** Apple's Auto read from a 512 px development and from the 2560 px development
  scaled to 512 px differ: tone-curve points by 0.01–0.02, one black point 0.031 against 0.008,
  shadow amounts 0.09–0.26 by up to 0.03. Reading each render's own development would draw a
  slightly different look per size; one reading point is needed.
- **[measured]** The reading itself (scale to 512 px, render, `autoAdjustmentFilters`) takes
  18–40 ms after the first.
- Chosen: the as-shot development at the stored preview's size (2560 px), the one Auto reads
  (ADR 0068). A thumbnail of a RAW whose pipeline is as shot — enrichment's render of nearly
  every RAW — reads it from its own development, held once in memory.

## Cost through Otos's renderer

**[measured]** Through `ImageRenderer.background` on the reference set's 31 Sony ARWs (RAW9),
one at a time, load average 16–18 (other sessions' builds), median of the 31:

| Render | Median ms | Note |
|---|---|---|
| Thumbnail and preview (2560 px), look off | 976 | the render enrichment makes of every RAW |
| The same, look on | 1051 | +75 ms (+8 %): the development held in memory once and read |
| Look on, Exposure +0.3 | 2157 | the pipeline is not as shot: the RAW develops once more for the reading |
| Full size, look on minus look off | +851 | an export: the reading's own development (5 RAWs) |

- The thumbnail path, which a library's first enrichment and a Settings flip pay for every RAW,
  costs 8 % more. The second development falls on renders that are rare: an edited RAW's
  enrichment re-render (the edit pane renders a save's products itself, reading the look once per
  open photo), a cropped or exposed RAW's full-resolution loupe view, and an export.
- A Settings flip, or the upgrade to v87, re-renders every rendered RAW: about a second each on
  this machine, in the background.

## The upgrade

**[measured]** v87 on a generated catalog of the reference library's shape (2.35 GB, 166,990
rows; `CatalogMigrationCostTests`, load 18): 266 ms, 17.9 MB of write-ahead log, the file's size
unchanged. Releasing the rendered RAWs (about 6,000 in that catalog) also makes their render
signatures, search embeddings and search text owed, as any new rendering does: they are read from
the current thumbnail now and again once the RAW is drawn with its look.

## Limits

- One camera (Sony ARW), one Mac; RAW8-only cameras not measured.
- Timings under concurrent load from other sessions.
