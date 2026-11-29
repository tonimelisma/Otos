# Scheduling downloads for the photos on screen

Date: 2026-11-28. The question: why the grid of a cloud-only library shows placeholders for
the photos on screen for tens of seconds, and how downloads should be scheduled so the tiles
the user is looking at never wait behind the library's backlog.

## What happened (installed 1.0.12, a OneDrive library of a reference library's size)

The unified log of one launch, read with `script/logs.sh show`:

- At launch the backlog handed four videos to the materializer (517 MB, 287 MB and two more
  over the 256 MB large-video threshold). Two downloaded; two waited inside
  `MaterializationCoordinator` behind `largeVideoCap` (`op=materialization.admission
  phase=blocked reason=largeVideoCap`), transferring nothing.
- The enrichment hand-off (`EnrichmentSchedule.takeSubmissions`) allows
  `backgroundPerRootCap + 1 = 5` outstanding transfers per root, and counts a transfer from
  hand-off until it finishes. The four videos held four of the five; the photos on screen
  shared the fifth, so they downloaded one at a time.
- One on-screen photo was claimed at 19:08:42.070 and handed off at 19:09:27.056: it waited
  45 s for a download that took 1.1 s.

The on-screen rows were ordered first everywhere (ENR-018 claims them first;
`takeSubmissions` orders them first), but first in a queue that moves one place at a time is
still a long wait, and the materializer receives them as `background`, indistinguishable from
the backlog.

## How the design came to this

- Until 2026-07-14, a viewport row's dataless download "ran immediately" and non-viewport
  eager downloads reserved "the final download slot for viewport work"
  (`EnrichmentCoordinator` file guide at `f9be175d^`).
- #122 (2026-07-14) unified every download under one `MaterializationCoordinator` to fix
  loupe latency (research 2026-07-14). The loupe got `interactive`; viewport downloads became
  `background`, and the exemption was dropped.
- 2026-10-31 raised `backgroundPerRootCap` from one to four.

## Measured download behaviour (99 transfers, one week of the installed app's log)

| transfer | size | provider time | rate |
|---|---|---|---|
| still, alone or beside two videos | 0.2–5.6 MB | 0.5–1.1 s typical, up to 6.6 s (first of a launch) | 0.2–6 MB/s |
| video | 55–517 MB | 5–36 s | 10–16 MB/s |

- A still costs about half a second to a second however large it is: its time is the
  provider's per-file latency, not bandwidth. Stills downloaded beside two running video
  transfers took 0.6–0.9 s, the same as alone.
- A video's time is bandwidth: 13–16 MB/s each with two running.
- The log holds no stretch with more than four transfers in flight, so how the provider
  scales past four concurrent requests is unmeasured.

## What earlier research established about the provider

- The provider exposes no transfer handle, priority, or reordering for a request once issued
  (research 2026-07-14). It acknowledges no request and reports no refusal, so Otos re-asks
  every 1 s (background) or 500 ms (interactive) to notice a dropped one (research
  2026-10-23). In the log above most stills needed one re-request.
- Flooding it is harmful: in the 2026-07-14 incident about 919 requests entered in 30 s, and
  a photo opened in the loupe waited 120 s across 114 re-requests before timing out. What the
  provider did internally was never observed.
- No OneDrive concurrency limit is documented in that research; the number of transfers the
  provider serves at once is unknown.

The consequence for scheduling: a request handed to the provider joins a queue Otos can
neither see, reorder nor cancel. Every request Otos issues beyond what the provider serves at
once is a commitment the next on-screen request waits behind.

## The model: a non-preemptive priority queue with a saturated backlog

- Two classes share one resource, the provider's bandwidth (and whatever concurrency it
  serves). The on-screen class F is worth its latency, and its demand is replaced whole on
  every scroll. The backlog B (every other row of the library) is worth only its
  throughput, and it never empties.
- Service is non-preemptive: an issued download cannot be reprioritized, and cancelling it
  may not stop the transfer. No download is ever wasted, because ENR-008 downloads
  everything, so staleness changes the order of work and never whether it is worth doing.
- Cobham's formula for non-preemptive priority classes,
  `E[W_k] = E[R] / ((1 − σ_{k−1})(1 − σ_k))` with `E[R] = ½ Σ_all λ_j E[S_j²]`, says the top
  class waits out the residual of the job in service, summed over every class. With a saturated
  backlog, the wait tends to the backlog's mean residual life `E[S_B²] / 2E[S_B]`, the
  inspection paradox: an arrival lands during a long job. Priority does nothing about this
  term. Only what is in service when F arrives changes it.
  (Technion IE recitation, <https://serveng.technion.ac.il/files/Recitations/rec13_gen.pdf>;
  Harchol-Balter, *Performance Modeling and Design of Computer Systems*, ch. 23 and 30,
  <https://www.cs.cmu.edu/~harchol/PerformanceModeling/book.html>.)
- With sizes 1,000× apart this term dominates. Illustratively, if 5 % of backlog jobs are
  36 s videos and the rest 1 s stills, videos hold 65 % of slot-time. With four shared slots,
  all four hold videos about 18 % of the time, and an on-screen arrival then waits up to
  36 s: the 45 s observed.
- Bandwidth is shared, roughly fairly, between concurrent transfers (processor sharing). A
  large job then slows a small one rather than blocking it: `T_F ≤ (k+1)·s/B` with k
  background flows in flight. If the provider serves in order instead, the small one waits
  behind the bytes ahead of it. Under either discipline, if no new background starts once F
  arrives, `T_F ≤ (s + W_B)/B`, where W_B is the background bytes in flight. Which discipline
  OneDrive follows is measured below.
- So the two levers are how many background transfers are in flight, and how many bytes
  they hold. A slot count shared by both classes is neither.

### What this rules out

- **More shared slots.** They shorten the wait for a slot, but every extra background flow
  dilutes the on-screen photo's bandwidth (16 flows: up to 17× slower than alone), and every
  extra request issued to the provider is a commitment F may wait behind.
- **Strict priority on shared slots alone.** F is next to get a slot, but it still waits out
  the residual of whatever holds the slots.
- **Cancelling background work to make room.** Cancellation may not stop the provider's
  transfer, so it can lose the result and keep the bandwidth consumed.

### The standard pieces that bound F's latency

- **Reserved capacity (telecom trunk reservation).** Background is admitted only while more
  than r slots are free; on-screen work takes any free slot. It is described as "simple,
  robust and extremely effective", and is asymptotically optimal in single-resource loss
  systems (Hunt & Laws 1997,
  <https://www.projecteuclid.org/download/pdf_1/euclid.aoap/1043862424>; CCITT E.525,
  <https://stuff.mit.edu/afs/net/dev/reference/ccitt/1992/e/e525.asc>). Idle reserved slots
  cost nothing once the background's own slots saturate the bandwidth.
- **Foreground gating.** No new background starts while on-screen demand is pending or in
  flight. This is Windows BITS, which uses "idle network bandwidth" and gives lower priorities
  no transfer time until higher ones finish
  (<https://learn.microsoft.com/en-us/windows/win32/bits/about-bits>), and Chromium's
  ResourceScheduler, which "does not dispatch low priority requests on the network if they are
  expected to contend for network resources with higher priority requests"
  (<https://chromium.googlesource.com/chromium/src/+/refs/tags/77.0.3838.3/services/network/resource_scheduler.cc>).
  Its failure mode is starving the backlog while the user scrolls without pause, which costs
  nothing here: the backlog has no latency value and resumes when the screen's demand is met.
- **Short low-level queues.** "Keep low-level queues short so higher-level policies take
  effect more quickly" (Dean & Barroso, "The Tail at Scale", CACM 2013,
  <https://research.google/pubs/pub40801/>). The provider is Otos's low-level queue: Otos
  should issue it no more than it serves at once, and hold its own queue, which it can
  reorder.
- **Shortest first within the backlog, and large jobs in their own lane.** Smallest-first
  maximizes thumbnails per second at no throughput cost (SRPT, Harchol-Balter et al., ACM TOCS
  2003, <https://www.cs.cmu.edu/~harchol/Papers/tocs257.pdf>; pFabric, SIGCOMM 2013,
  <https://people.csail.mit.edu/alizadeh/papers/pfabric-sigcomm13.pdf>), and it makes it
  unlikely that F arrives while a video is in service. At most one large job in flight, with
  small jobs free to use the capacity it leaves (size-interval assignment with cycle stealing,
  <https://www.cs.cmu.edu/~harchol/Papers/cmu.02.158.pdf>), bounds what one video can hold.
- **Stale demand: a set, late-bound, demoted rather than dropped.** The screen's demand is a
  set replaced on every viewport change, not a queue appended to. LIFO is what systems use
  when they cannot know what is still wanted (Facebook's Adaptive LIFO,
  <https://blog.acolyer.org/2015/11/19/fail-at-scale-controlling-queue-delay/>), and Otos
  knows. Which on-screen row gets a freed slot is decided when the slot frees, against the
  viewport then (late binding, Sparrow, SOSP 2013,
  <https://amplab.cs.berkeley.edu/wp-content/uploads/2013/11/p69-ousterhout.pdf>), so a fast
  scroll never issues the screens it passed. A row that scrolls off before it is issued goes
  back to the backlog (UIKit's `cancelPrefetchingForItemsAt`,
  <https://developer.apple.com/documentation/uikit/prefetching-collection-view-data>). One
  already issued finishes, counted as background from then on, so its reserved slot is free for
  the new screen at once.

## POC: how the OneDrive provider serves concurrent requests

A command-line probe (`FileManager.startDownloadingUbiquitousItem(at:)`, re-asked every 1 s
while `SF_DATALESS` stays set, as `FileMaterialization` does; the flag sampled every 20 ms)
ran against 0.5–4 MB stills of one month of a OneDrive library, the oldest month, so the
installed app's newest-first backlog was not reaching them. It wrote nothing but the
downloads, which leave the files local, as enrichment would.

### A: k stills requested at once (fresh files each batch)

| k | all done after | throughput |
|---|---|---|
| 1 | 4.7 s | 0.35 MB/s |
| 2 | 1.5 s | 1.8 MB/s |
| 4 | 3.1 s | 1.7 MB/s |
| 8 | 4.4 s | 3.4 MB/s |
| 16 | 7.3 s | 5.5 MB/s |
| 32 | 7.7 s | 8.2 MB/s |

### B: 32 stills, then one more ("the photo scrolled to") 0.5 s later

- The 32 completed in clusters at about 0.7–1.5 s (9), 3.2–3.9 s (9), 4.0–4.6 s (6),
  5.5 s (6) and 6.1–6.4 s (2). The provider serves a bounded number at a time, about six to
  nine, and queues the rest.
- The later request finished last of 33, 6.0 s after it was asked; the same kind of still
  alone took 0.9 s (C). The first of the 32 to be asked also finished near the end, so the
  provider's order is neither first-come nor last-come.
- Nothing was ignored for good: all 97 stills arrived. Most needed re-asking: 1 to 6
  re-requests, more the longer a still waited.

### What the POC establishes

- The provider has an internal concurrency of roughly eight with a queue behind it, and the
  queue's order is its own. A request Otos issues joins that queue with no precedence over
  anything issued before it.
- A still's time is per-file latency, so throughput rises with requests in flight (8.2 MB/s at
  32 against 1.7 MB/s at 4). The backlog wants many in flight; the photo on screen wants the
  provider's queue empty when it is asked. This is the trade-off the design must settle.

## Practice: how mature systems keep the screen ahead of the backlog

- **Reserved capacity for what is visible.** Nuke's data-loading queue runs 6 tasks, and work
  below `.normal` priority may hold at most 3 of them (`reservedTaskCount: 3`), so visible work
  always finds a slot (`Sources/Nuke/Pipeline/TaskQueue.swift`). Fresco keeps separate caps
  for high- and low-priority fetches and warns that a fetcher without priority support lets
  prefetches slow on-screen images (`PriorityNetworkFetcher`). While Chrome's "tight mode" is
  on, requests below High share a limit of 2, against 1,024 normally
  (`resource_load_scheduler.cc`).
- **Hold low priority while high priority loads.** Chromium's ResourceScheduler holds
  "delayable" requests (6 per host, 10 per client) and does not dispatch them while they
  would contend with higher-priority ones (`resource_scheduler.cc`).
- **Priority follows visibility, at the moment of dispatch.** Blink starts images at Low and
  raises a visible one to High after layout. It never lowers one that scrolls away, "to avoid
  priority churn", and never cancels one in flight (`resource_fetcher.cc`). Fresco re-queues a
  request whose priority changes; Nuke runs a shared download at the highest priority any
  requester asked for, so a visible cell lifts a prefetch already started.
- **A separate, small lane for speculative work.** Nuke's `ImagePrefetcher` runs at `.low`
  with at most 2 in flight; SDWebImage's prefetcher 3 at LowPriority; Kingfisher's 5.
  UIKit's prefetching is "adaptive" and stops during fast continuous scrolling (WWDC16
  session 219), and `cancelPrefetchingForItemsAt` arrives as cells scroll out of view.
- **Nobody downloads an original to draw a grid thumbnail.**
  - iCloud Photos keeps server-side derivatives per asset. A third-party client's field names
    (`resJPEGThumbRes`, `resJPEGMedRes`, …) show the ladder.
  - Google Photos renders any size from `baseUrl=wW-hH`.
  - Immich grids use server WebP thumbnails, and its mobile app cancels a tile's request when
    its last listener leaves.
  - Lightroom pushes proxies and 2,560 px smart previews.
  - On macOS the hook for sync folders is `NSFileProviderThumbnailing`: the system asks the
    provider for a remote item's thumbnail, caches it by item version, and cancels it through
    `Progress` when it is no longer wanted. Which providers implement it is not documented.
  - Otos already follows this pattern for Immich accounts: a visible row paints from the
    server's own preview (ADR 0046, `ImmichAccounts.showVisible`).

Sources: <https://github.com/kean/Nuke/blob/main/Sources/Nuke/Pipeline/TaskQueue.swift>,
<https://github.com/kean/Nuke/blob/main/Sources/Nuke/Prefetching/ImagePrefetcher.swift>,
<https://frescolib.org/javadoc/reference/com/facebook/imagepipeline/producers/PriorityNetworkFetcher.html>,
<https://chromium.googlesource.com/chromium/src/+/main/third_party/blink/renderer/platform/loader/fetch/resource_fetcher.cc>,
<https://chromium.googlesource.com/chromium/src/+/main/third_party/blink/renderer/platform/loader/fetch/resource_load_scheduler.cc>,
<https://chromium.googlesource.com/chromium/src/+/main/services/network/resource_scheduler/resource_scheduler.cc>,
<https://github.com/SDWebImage/SDWebImage/blob/master/SDWebImage/Core/SDWebImageDownloaderConfig.h>,
<https://asciiwwdc.com/2016/sessions/219>,
<https://developer.apple.com/documentation/uikit/uicollectionviewdatasourceprefetching>,
<https://github.com/icloud-photos-downloader/icloud_photos_downloader/blob/master/src/pyicloud_ipd/services/photos.py>,
<https://developers.google.com/photos/library/guides/access-media-items>,
<https://github.com/immich-app/immich/blob/main/mobile/lib/presentation/widgets/images/remote_image_provider.dart>,
<https://helpx.adobe.com/lightroom-classic/desktop/viewing-photos/lightroom-smart-previews.html>,
<https://developer.apple.com/documentation/fileprovider/nsfileproviderthumbnailing>.

## Platform: the provider's own thumbnails

- `NSFileProviderThumbnailing`: for a remote item "the system can't generate thumbnails …
  Instead, it calls" the provider's `fetchThumbnails`, caches the result until the item's
  content version changes, and cancels it through `Progress`
  (<https://developer.apple.com/documentation/fileprovider/nsfileproviderthumbnailing/fetchthumbnails(for:requestedsize:perthumbnailcompletionhandler:completionhandler:)>;
  an Apple engineer: used by Quick Look "when the item is not downloaded locally",
  <https://developer.apple.com/forums/thread/729844>).
- The installed OneDrive extension (26.213.1101) implements it (`fetchThumbnailsForItemIdentifiers:`
  in its binary). Microsoft documents thumbnails of online-only files for "over 300 different
  file types" and none for images over 100 MB
  (<https://support.microsoft.com/en-au/onedrive/save-disk-space-with-onedrive-files-on-demand-for-mac>,
  <https://support.microsoft.com/en-us/onedrive/fix-missing-thumbnails-in-onedrive>).
- Its `Info.plist` sets `NSExtensionFileProviderDownloadPipelineDepth = 128`, the SDK's maximum.
- No public API cancels, pauses or reprioritizes a download once issued; `NSFileCoordinator`'s
  cancel frees only the waiter. OneDrive does not adopt `NSFileProviderPartialContentFetching`,
  so any read of a dataless file downloads all of it: an embedded JPEG or a video's first frame
  cannot be read alone (<https://developer.apple.com/documentation/fileprovider/nsfileproviderpartialcontentfetching>).
- Elsewhere a Finder thumbnail regeneration was found to force a download (iCloud Drive, 2023,
  <https://eclecticlight.co/2023/08/06/last-week-on-my-mac-are-we-ready-for-dataless-files/>),
  so whether a provider serves thumbnails without downloading is per provider, and measured.

### POC: QuickLook on dataless OneDrive files

`QLThumbnailGenerator.generateBestRepresentation`, `.thumbnail` only, scale 2, from a plain
command-line process, on files never touched before:

| request | returned | time | still dataless after |
|---|---|---|---|
| 9 stills, 256 pt | `thumbnail`, 384×512 | 0.5–1.0 s | all |
| 1 video (mp4), 256 pt | `thumbnail`, 512×288 | 0.5 s | yes |
| 3 stills, 1,280 pt | `thumbnail`, 1,920×2,560 or 2,560×1,920 | 0.5 s | all |
| 32 stills at once, 256 pt | `thumbnail` | all within 2.2 s | all |
| 16 stills at once while a 269 MB video and 4 stills downloaded | `thumbnail` | all within 3.9 s | all |

The provider serves a 2,560 px image, the size of Otos's stored preview (ENR-016), for a
cloud-only file in about half a second, without downloading it; a screenful arrives in two
seconds, and background downloads slow it about twofold. The files the download probes
fetched were returned to dataless afterwards (`evictUbiquitousItem`; 117 of 117 confirmed,
0 bytes allocated).

### POC: the provider's images against Otos's own, by kind, and at volume

**Same picture.** 24 stills Otos had already rendered and that macOS had since made dataless
again were asked for at 1,280 pt. Every provider image:
- had the same orientation and the same pixel size as Otos's stored 2,560 px preview;
- had a 64×64 luma correlation of 0.998–1.000 with it;
- had as much 1:1 detail (mean absolute Laplacian over a 512 px centre crop): a real
  rendering, not an upscale.

Four differed in mean luma by 8–9 of 255, which is consistent with a different tone mapping
(HDR or colour handling; not established). All 24 stayed dataless.

**By kind** (four dataless files each, 1,280 pt; none materialized):

| kind | result | time |
|---|---|---|
| HEIF, WebP, AVIF, PNG | real images | 0.35–8.5 s |
| ARW, DNG (RAW) | 2,048 px images | 8–15 s |
| TIFF | 2,048 px images | 6–57 s |
| GIF | 18×15 px: unusable | 0.4–0.7 s |
| AVI | 3 of 4 | 0.9–7 s |
| MKV | error | — |
| video (MOV, MP4) | image up to about 235 MB; error from about 269 MB up (14 of 14 and 10 of 10) | 0.5 s |

When the provider has no image, QuickLook answers `QLThumbnailErrorDomain` code 3, "Could
not download a thumbnail for cloud item". It never fell back to reading the file: across
these runs 0 of about 360 requests materialized a file.

**At volume.** 290 untouched files (102 of them videos), 32 at a time, at 1,280 pt, took
19.8 s: about 15 a second. Latency was p50 2.0 s, p90 5.3 s and p99 6.2 s, queueing behind
the window. All 188 stills got images; 49 videos, the large ones, got the error. At that rate
a 150,000-item library is about three hours of provider requests.

**Re-asking.** 16 stills asked once and never again all arrived (5.5 s); 16 re-asked every
second arrived in 2.9 s. In this one run the provider dropped nothing, and re-asking appeared
to hurry it.

**Sustained, for throttling.** 3,000 untouched stills drawn at random from every OneDrive
folder, 32 at a time, at 1,280 pt, took 165 s: about 18 a second, steady in every 30 s stretch
(15–20 a second, p50 1.0–1.5 s, p90 2.6–4.9 s), with no sign of throttling over that span. Two
answered code 3; both answered with an image when asked again minutes later, so a failure of
this kind is not kept as a lasting "no thumbnail". None materialized. The probe's resident
memory peaked at 19 MB: the images are not held decoded in the asking process.

**Size and disk.** A 128 pt request took as long as a 1,280 pt one (300 each, 28 s), so the
provider sends a large image whatever the size asked, and asking for 2,560 px costs nothing
more. A second request for the same files came from the system's cache (300 in 3.1 s). The
cache sits in a folder Otos cannot read (`com.apple.QuickLook.thumbnailcache`, operation not
permitted); free space fell by 0.4–1.3 MB per 2,560 px image across these runs, and the system
was also freeing space meanwhile, so its exact growth is not measurable from outside.

**Colour.** Otos's stored previews are Display P3 with no gain map. Of the provider's 24
images, 3 were Display P3, 2 sRGB and 19 carried an embedded profile with no standard name, so
each image's own profile must be read, as ADR 0046 §7 already does for Immich's. The four
stills whose tone differed are not explained by HDR: Otos's previews carry none.

**Video frames.** For 12 videos Otos had rendered (each under 230 MB), the provider's image
was a different frame from Otos's thumbnail: same shape, luma correlation 0.05–0.98, most
about 0.5. A video's tile changes its frame when Otos's own rendering replaces the provider's.

**Disk cleanup.** The download probes left 149 files local; each was returned to dataless with
`evictUbiquitousItem` and confirmed (`SF_DATALESS` set, 0 bytes allocated).

### What could not be measured here

- Throttling over hours: the run above covers 165 s; a library walk is hours long (about
  2.5 h for 150,000 items at 18 a second). The lane's own logs measure it in use.
- Other providers: only OneDrive and iCloud Drive are installed here, and iCloud Drive holds no
  media. Apple documents that Quick Look reads the actual file of common types under 1 MB in
  iCloud Drive, which downloads it.
- Whether a re-ask makes the provider start a second transfer: nothing outside the provider
  shows it.
- The download concurrency at which still throughput stops rising: the probes reached 32 in
  flight without a knee; the in-app measurement covers the values the scheduler uses.

Companion research passes of the same date:
- [Scheduling theory for non-preemptive downloads](2026-11-28-scheduling-theory-for-non-preemptive-downloads.md)
- [How mature systems schedule on-screen and background image work](2026-11-28-viewport-loading-practice.md)
- [File Provider thumbnails and download control](2026-11-28-file-provider-thumbnails-and-download-control.md)
- [Quick Look thumbnail pitfalls](2026-11-28-quicklook-thumbnail-pitfalls.md)
- [Admission control: design method, adaptive limits, failure modes](2026-11-28-admission-control-and-design-method.md)

## Alternatives

| | design | why it wins or loses |
|---|---|---|
| 0 | Shared slots (today) | The observed failure: on-screen stills one at a time behind videos. |
| 1 | More slots, or on-screen downloads exempt from the background caps | Every issued request joins the provider's unordered queue, so the photo scrolled to waits behind the screen just left (B: 6 s behind 32). Bandwidth dilutes with every flow. A 256 px tile still costs a whole download, a video tile 30–50 s. |
| 2 | Strict priority on shared slots | Still waits out the residual of what holds the slots (Cobham). |
| 3 | Preempt or cancel background to make room | Not possible: no cancel reaches the provider's transfer. |
| 4 | Reserved download slots for the screen (trunk reservation) and foreground gating | Bounds the wait for a slot, but each tile still costs a whole download, and the provider's queue in front of it is the background already issued. Right for the downloads that remain (below), wrong as the way the screen gets its images. |
| 5 | Range reads of the embedded preview | Impossible: OneDrive has no partial-content support. |
| 6 | OneDrive's Graph API thumbnails | Needs a Microsoft sign-in, a path-to-item mapping and a new network dependency, and leaves the filesystem as source of truth; QuickLook reaches the same images through the provider. |
| 7 | **The provider's own images through QuickLook, as source-provisional products** | No download, half a second, 2,560 px, a screenful in two seconds. What every cloud photo app does, and what Otos already does for an Immich account (ADR 0046 §7). |

## Decision

### 1. The screen's images come from the provider, not from downloads

- A row in a provider-backed root with no stored images is given the provider's image through
  `QLThumbnailGenerator` (`.thumbnail` only, 1,280 pt at scale 2), drawn into Otos's preview and
  256 px thumbnail as **source-provisional products** (ADR 0046 §7): stamped with the
  `(size, mtime)` they were made for, kept as overlay, and replaced only by Otos's own rendering
  of the original once it is downloaded.
- **A lane of its own.** These requests never take a download slot. The lane serves the rows
  on screen first, then every other row owed images, newest first, as the Immich walk does.
- **Late binding.** When a request in the lane finishes, the next one is picked from the
  rows on screen at that moment, in screen order. Rows that scrolled away before being asked
  go back to the walk. A request already asked for finishes (half a second) and is kept.
- **Never a download by accident.** The lane asks only for files the provider is shown to
  serve without materializing, and re-reads `SF_DATALESS` after each answer. A provider that
  materialized a file is recorded as not serving thumbnails for that root, and the lane stops
  asking it. Which providers and kinds qualify (OneDrive stills and mp4 are shown here; RAW,
  stills over 100 MB, MOV, iCloud Drive, Dropbox, Google Drive are not) is measured in the
  increment that builds it.

### 2. Downloads keep one capacity owner, reserved room and gating

Downloads remain: originals for Otos's own rendering, metadata and digest (ENR-008), the
loupe's full resolution, edits, copies and exports. For them:

- **One owner of capacity.** `MaterializationCoordinator` alone decides what runs. Enrichment
  hands demand to it without a second slot count, so no request sits handed off and blocked
  while it holds room: the four videos holding four of five places was that double count.
- **Reserved room for what a person waits on.** Background holds at most N − r of the N
  transfers Otos issues to the provider; r are kept for interactive and command work. The
  provider's queue in front of a person's request is then at most N − r background requests.
- **Gating.** While a person's download is pending or in flight, no new background transfer
  starts. Background resumes when it completes: a fact, not a timer (ADR 0033).
- **Size-aware backlog.** Background goes smallest first, so it is rarely holding a video
  when a person's request arrives. Large videos keep their own bound and never hold room that
  stills or a person's work need. A video does not block a still inside the provider
  (D and E above); it shares bandwidth.
- **N and r are measured, not guessed.** Still throughput rises with requests in flight
  (8.2 MB/s at 32, 1.7 MB/s at 4), and a person's request waits behind what is in flight
  (6 s behind 32). The increment measures both on a generated library's worth of requests
  and records the chosen values with that trade-off.

### What this answers

- **The screen never waits for downloads**: its images come through a lane that downloads
  nothing, and only the screen it is showing now is asked for.
- **Reserved capacity**: yes, twice over: the screen has a lane of its own, and among
  downloads a person's work always finds room that the backlog cannot take.
- **Scrolling**: the next request is chosen when a slot frees, from the screen as it is then,
  so passed screens are never asked for, and what was asked for costs half a second.
