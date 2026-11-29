# 0064. The screen's images come from a cloud folder's provider

- Status: accepted
- Date: 2026-11-28

## Context and problem

Most of a library lives in cloud folders as dataless placeholders, and until now the only way
Otos drew a grid tile for one was to download the whole original and render it (ENR-008,
ENR-016). The provider has no priority, reordering or cancel for a download once asked, and it
queues what it is asked in an order of its own: a photo asked after 32 others waited 6.0 s
against 0.9 s alone, and a video tile cost 30–50 s. In 1.0.12 the photos on screen waited 45 s
behind background videos (ENR-018). The provider can instead hand Otos its own image of a
dataless file without downloading it: Quick Look asks it (`NSFileProviderThumbnailing`), and
OneDrive's answers in about half a second, up to 2,560 px, the same picture as Otos's own
rendering (`docs/research/2026-11-28-on-screen-download-scheduling.md`).

## Decision drivers

- The rows on screen paint within seconds of being shown, however large the backlog.
- Originals are never downloaded by accident (ADR 0008, `.claude/rules/media.md`).
- One owner decides how each row on screen without an image gets one.
- Otos's own rendering stays the truth: a source's image is provisional (ADR 0046 §7).

## Considered options

### Downloads only, the screen's first

- Good: one path for every image; Otos's rendering from the first.
- Bad: every tile costs a whole download, a video's 30–50 s; the provider's queue in front of
  the screen is whatever was issued before, and nothing reorders it.
- Failure modes: a screen of videos or a scroll past issued downloads leaves placeholders for
  tens of seconds.

### The provider's image through Quick Look, as source-provisional products

- Good: no download, half a second, a screenful in about two seconds; what every cloud photo
  app does, and what Otos already does for an Immich account (ADR 0046 §7).
- Bad: rests on behaviour Apple documents only for remote items and that providers implement
  as they choose; a video's image is a different frame from Otos's; four of 24 stills differed
  in tone.
- Failure modes: a provider that downloads to answer would break the no-accidental-download
  rule, so it is detected and stopped; a provider with no image of a file leaves that row to
  the screen's download.

### OneDrive's Graph API thumbnails

- Bad: a Microsoft sign-in, a path-to-item mapping, a new network dependency, and a second
  source of truth beside the filesystem, for the images Quick Look already reaches.

## Decision

The screen's images come from the provider, by `ScreenImages`, the one owner of how a row on
screen with no image to show gets one:

- A row of a folder library whose provider is measured to serve images without downloading
  (`ProviderImageSources`: OneDrive's, under `~/Library/CloudStorage/OneDrive-*`), whose file
  is dataless, whether or not enrichment has queued its download, is asked of the provider at the stored
  preview's size, `.thumbnail` only. The image is drawn into Otos's preview and thumbnail as
  source-provisional products (`SourceProducts`, the staging Immich's images use), stamped
  with the file's `(size, mtime)` and replaced only by Otos's rendering of the original, which
  enrichment still makes once the file is downloaded (ENR-008).
- Every other row on screen with no image, and one its provider has no image of, is the
  screen's download: `ScreenImages` tells the materializer (`showOnScreen`), which starts it
  ahead of the backlog (ENR-018). A row whose provider is being asked is not, so its download
  does not compete with its image.
- At most 16 requests are in flight, and at most 4 of the kinds the provider draws slowly (RAW,
  TIFF: 8–57 s). Which row gets a freed request is decided when it frees, against the screen as
  it is then: after a scroll, nothing more of the old screen is asked.
- A file local after the answer, with no Otos transfer of it before or after, was downloaded by its provider to
  answer: its library is not asked again in this process, and its rows on screen become the
  screen's downloads.
- Only the screen is asked. The rest of the library keeps getting its images from enrichment's
  downloads.

## Consequences

- A cloud-only photo on screen paints in about a second without a download; a large video,
  which OneDrive draws no image of, still downloads first.
- The system's Quick Look cache holds a copy of each image asked for, outside Otos's control
  and purged by the system under disk pressure. Asking only for the screen bounds it.
- Faces and search read the source's preview until Otos's rendering replaces it (ENR-026).
- A provider is added to `ProviderImageSources` only with a measurement that it serves images
  without downloading.

## Confirmation

ENR-037, validated by `ScreenImagesTests`: the provider's image painted for a cloud-only row on
screen; a row with no image the screen's download; a local file left to enrichment; a provider
that downloaded to answer not asked again; an unmeasured provider's rows the screen's
downloads; a scroll mid-pass asking the new screen next; only measured providers serving.

## Retirement proof

A measurement that the provider downloads files to answer, or that its images are not the
photo, or a platform that lets Otos reprioritize a download once asked.

## Reversal plan

Remove the provider from `ProviderImageSources`: every row on screen without an image becomes
the screen's download, as ENR-018 alone gives. The source-provisional products already stored
stay until Otos's rendering replaces them.
