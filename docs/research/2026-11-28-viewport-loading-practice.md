# How mature systems schedule on-screen vs. background image work

Research date: 2026-11-28. Sources are primary (source code at `main`, vendor docs) unless marked
"forum" or "inference".

## 1. Browsers (Chrome / Blink)

### Priority assignment
- Images start at Blink `kLow`. `ComputeLoadPriority` boosts `kVisible` images to `kHigh`;
  lazy-loaded images (`loading=lazy`) go to `kVeryLow` (that branch runs after the visibility
  check). Source: `third_party/blink/renderer/platform/loader/fetch/resource_fetcher.cc`
  https://chromium.googlesource.com/chromium/src/+/main/third_party/blink/renderer/platform/loader/fetch/resource_fetcher.cc
- First-N boost (`AdjustImagePriority`): `kBoostedImageTarget = 5` preload-scanner images larger
  than `kSmallImageMaxSize = 10000` px² get `kMedium`, only when `fetchpriority=auto`.
  web.dev confirms: Chrome 117+, first 5 large images Medium. https://web.dev/articles/fetch-priority
- Visibility is only known after layout: `UpdateImagePrioritiesAndSpeculativeDecodes()` re-runs
  `ComputeLoadPriority` for every still-loading image and calls `DidChangePriority`. **It only
  boosts, never lowers:** the code comment reads "Only boost the priority of an image, never lower
  it. This ensures that there isn't priority churn if images move in and out of the viewport."
  No code in this path cancels an off-screen in-flight image. (Same file, ~line 2957.)
- `fetchpriority=high` starts an image at High without waiting for layout; `fetchpriority=low`
  demotes even an in-viewport image. It is a hint. https://web.dev/articles/fetch-priority
- Lazy loading thresholds (hardcoded, not API-configurable): 1250 px from the viewport on 4G,
  2500 px on 3G or slower (lowered in July 2020 from 3000/4000). Images below the fold but within
  the threshold load at lower priority; far ones wait for scroll.
  https://web.dev/articles/browser-level-image-lazy-loading

### Concurrency / "tight mode" / delayable requests
- Renderer side (`resource_load_scheduler.cc`): `kTightLimitForRendererSideResourceScheduler = 2`,
  `kTightMediumLimitForRendererSideResourceScheduler = 2`, normal `kLimit… = 1024`. In `kTight`
  policy, requests below `kHigh` share the tight limit of 2; medium requests may run while fewer
  than 2 medium are running. `LoosenThrottlingPolicy()` switches to normal. Hidden/throttled frames
  get a cap; stopped frames get 0. Pending queue: highest priority head first; `SetPriority()` on a
  pending request removes and re-inserts it and calls `MaybeRun()`.
  https://chromium.googlesource.com/chromium/src/+/main/third_party/blink/renderer/platform/loader/fetch/resource_load_scheduler.cc
- Network service (`resource_scheduler.cc`): a request is "delayable" when its priority is below
  `net::MEDIUM` (`kDelayablePriorityThreshold`), and normally only if the origin does not support
  prioritization (HTTP/1.1). `kMaxNumDelayableRequestsPerHostPerClient = 6`; comment "Never exceed
  10 delayable requests in flight per client" (value from network-quality params). Non-delayable
  in-flight requests weigh against the delayable budget (`non_delayable_weight`). Reprioritization
  of a pending request re-queues it; if priority rose, it posts a task to start newly eligible
  work (`REQUEST_REPRIORITIZED`); a started request only gets its stored priority updated.
  https://chromium.googlesource.com/chromium/src/+/main/services/network/resource_scheduler/resource_scheduler.cc
- Net priority to HTTP/3 urgency: `urgency = HIGHEST(5) - priority` (HIGHEST→0 … IDLE→4,
  THROTTLED→5). Chrome's default incremental flag is `true` (`kDefaultPriorityIncremental`),
  deliberately unlike the spec default, "simultaneous requests are loaded concurrently and don't
  block one another". `net/quic/quic_http_utils.cc`, `net/base/request_priority.h`.

### RFC 9218 (Extensible Prioritization Scheme for HTTP)
- `u` urgency 0–7, default 3, lower = more important; 7 = background, should not be used for
  user-interaction responses (§4.1). `i` incremental boolean, default false (§4.2).
- Server: send higher urgency first; same urgency non-incremental in stream-ID order; same urgency
  incremental share bandwidth; avoid starving (§10); intermediaries may give low priority a small
  share (§10.1).
- Reprioritization: PRIORITY_UPDATE frame (HTTP/2 type 0x10; HTTP/3 0xF0700). §6's own example
  is a prefetch at `u=7` raised to `u=0` when the page needs it. Viewport is mentioned only as a
  hypothetical `visible` extension parameter (§4.3). https://www.rfc-editor.org/rfc/rfc9218.html

## 2. Image libraries for scrolling grids

### Nuke (iOS/macOS) — the most explicit design
- Priorities: `veryLow, low, normal, high, veryHigh` (`ImageRequest.Priority`).
- `ImagePipeline.Configuration`: `dataLoadingQueue = TaskQueue(maxConcurrentTaskCount: 6,
  reservedTaskCount: 3)`; decoding 2, processing 2, encoding 1; `isTaskCoalescingEnabled = true`;
  `isResumableDataEnabled = true`; progressive decoding off by default (0.5 s interval).
  https://github.com/kean/Nuke/blob/main/Sources/Nuke/Pipeline/ImagePipeline%2BConfiguration.swift
- `TaskQueue`: per-priority buckets, highest first, FIFO within a priority. `reservedTaskCount` =
  "the number of slots that the work with a priority lower than `.normal`, such as prefetching,
  can't take, so that the work added at a higher priority finds a free slot even when there is
  more low-priority work than slots. The low-priority work always gets at least one slot." So
  prefetch uses at most 6−3 = 3 data-loading slots; visible work always finds a slot. Raising a
  running task's priority frees its low-priority slot; a pending task moves buckets (appended when
  raised, prepended when lowered); cancelling a pending op removes it.
  https://github.com/kean/Nuke/blob/main/Sources/Nuke/Pipeline/TaskQueue.swift
- Coalescing + priority bump: a shared `AsyncTask`'s priority is the **max of its subscribers'**
  priorities, propagated to its operation and its dependency (data load). When the last
  subscriber leaves, the task is cancelled (operation cancelled, dependency unsubscribed). So a
  visible cell requesting an image the prefetcher is already loading at `.low` raises that load
  in place. https://github.com/kean/Nuke/blob/main/Sources/Nuke/Tasks/AsyncTask.swift
- `ImagePrefetcher`: default priority `.low`, `maxConcurrentRequestCount = 2`, destination
  `.memoryCache` (decode) or `.diskCache` (data only, less CPU); skips memory-cache hits;
  `stopPrefetching(with:)` cancels; `isPaused` lets in-flight finish and holds the rest.
  https://github.com/kean/Nuke/blob/main/Sources/Nuke/Prefetching/ImagePrefetcher.swift

### SDWebImage
- Downloader: `maxConcurrentDownloads` default 6, `downloadTimeout` 15 s, `executionOrder`
  default FIFO; `SDWebImageDownloaderLIFOExecutionOrder` = "stack style (last-in-first-out)".
  `LowPriority`/`HighPriority` options set both queue priority and task priority.
  https://github.com/SDWebImage/SDWebImage/blob/master/SDWebImage/Core/SDWebImageDownloaderConfig.h
- Prefetcher: `maxConcurrentPrefetchCount` default 3, default option `SDWebImageLowPriority`;
  a new `prefetchURLs` call does not cancel earlier batches (token per batch).
  https://github.com/SDWebImage/SDWebImage/blob/master/SDWebImage/Core/SDWebImagePrefetcher.h

### Kingfisher
- `ImagePrefetcher.maxConcurrentDownloads = 5`; skips memory/disk-cached; `stop()` cancels all.
  No priority set in the prefetcher itself.
  https://github.com/onevcat/Kingfisher/blob/master/Sources/Networking/ImagePrefetcher.swift

### Fresco (Facebook image pipeline, Android)
- `PriorityNetworkFetcher`: two queues; hi-pri (on-screen) FIFO **or LIFO** per `isHiPriFifo`;
  low-pri (prefetch) always FIFO; separate caps `maxOutstandingHiPri` / `maxOutstandingLowPri`;
  a priority change takes the request out and re-enqueues it; `inflightFetchesCanBeCancelled`.
  https://frescolib.org/javadoc/reference/com/facebook/imagepipeline/producers/PriorityNetworkFetcher.html
- Prefetch: `prefetchToDiskCache` (no decode, less CPU) vs `prefetchToBitmapCache`; cancel via
  `DataSource.close()`. Warning: with a fetcher lacking priority support "prefetch requests may
  slow down images which are immediately required on screen" (OkHttp/HttpUrlConnection fetchers
  don't support priorities). https://frescolib.org/docs/prefetching.html
- Also present in source: `ThrottlingProducer`, `PriorityStarvingThrottlingProducer`.

### Glide
- `RecyclerViewPreloader` loads ahead in the scroll direction, tracking direction/speed;
  `maxPreload` items, suggested 2–3 rows; preload request must match bind request exactly (same
  size/options) or the cache key misses. https://bumptech.github.io/glide/int/recyclerview.html
- Reusing a target cancels its previous request ("any previously started requests will be
  cancelled"); `into(view)` again or `clear(view)` replaces/clears. Failing to clear can "block
  more important loads". https://bumptech.github.io/glide/doc/targets.html

## 3. UICollectionView / NSCollectionView prefetching
- `prefetchItemsAt`: advance warning to trigger async loads; "isn't necessarily called for every
  cell", so `cellForItemAt` must cope with work not started, in flight, or done (suggested
  approach: one `Operation` per item, created in prefetch, looked up or created in
  `cellForItemAt`). https://developer.apple.com/documentation/uikit/uicollectionviewdatasourceprefetching
- `cancelPrefetchingForItemsAt`: called "as cells scroll out of view"; you cancel the operations.
- `isPrefetchingEnabled` default true; also spreads cell creation over multiple layout passes.
- WWDC16 219 (What's New in UICollectionView in iOS 10): index paths are ordered (earlier needed
  sooner); prefetch is "adaptive" — during very fast scrolling with no idle periods it does not
  prefetch; use cancel to cancel *or lower the priority* of pending loads when direction
  changes; start work on GCD/OperationQueue immediately. https://asciiwwdc.com/2016/sessions/219
- WWDC18 225 (A Tour of UICollectionView) has no prefetch guidance; only layout-query cost
  (binary search in `layoutAttributesForElements(in:)`). https://developer.apple.com/videos/play/wwdc2018/225/
- AppKit has `NSCollectionViewPrefetching` (`prefetchItemsAt`, `cancelPrefetchingForItemsAt`,
  `NSCollectionView.prefetchDataSource`); Apple's doc pages for it have no prose.
  https://developer.apple.com/documentation/appkit/nscollectionviewprefetching
- Apple's PhotoKit grid sample (`AssetGridViewController.updateCachedAssets`): preheat rect =
  visible rect extended by half a screen above and below (2× visible height); recompute only when
  `abs(midY delta) > view.bounds.height / 3`; `startCachingImages` for newly-entered rects,
  `stopCachingImages` for exited ones; thumbnail size = cell size × screen scale; `options: nil`
  (network access off by default).
  https://developer.apple.com/library/archive/samplecode/UsingPhotosFramework/Listings/Shared_AssetGridViewController_swift.html

## 4. Photo apps with cloud libraries
- **Apple Photos / iCloud Photos**: Optimize Storage keeps "space-saving versions" on device,
  originals in iCloud, optimizing least-accessed first. https://support.apple.com/en-us/108782
  iCloud stores server-side derivatives per asset: CloudKit record fields `resJPEGThumbRes`,
  `resJPEGMedRes`, `resJPEGLargeRes`, `resJPEGFullRes`, `resVidSmallRes/MedRes/FullRes` beside
  `resOriginalRes` (reverse-engineered client, icloudpd:
  https://github.com/icloud-photos-downloader/icloud_photos_downloader/blob/master/src/pyicloud_ipd/services/photos.py).
  So grid thumbnails never require the original. PhotoKit: `requestImage` with `.opportunistic`
  delivers a degraded image first (`PHImageResultIsDegradedKey`) then high quality;
  `isNetworkAccessAllowed` default false (result reports `PHImageResultIsInCloudKey`);
  `cancelImageRequest`; `PHCachingImageManager` for batch preheating grids.
  https://developer.apple.com/documentation/photos/phcachingimagemanager ,
  https://developer.apple.com/documentation/photos/phimagemanager/requestimage(for:targetsize:contentmode:options:resulthandler:)
- **macOS File Provider (iCloud Drive and third-party sync)**: `NSFileProviderThumbnailing`
  (macOS 11+): "the system can't generate thumbnails for remote items. Instead, it calls this
  method to request thumbnails for items stored on a remote server"; cached by `itemVersion`;
  returns `Progress` the system cancels "if the thumbnails are no longer needed". Which providers
  implement it (iCloud Drive, Dropbox, Google Drive, OneDrive) is not documented — unknown.
  https://developer.apple.com/documentation/fileprovider/nsfileproviderthumbnailing
- **Google Photos**: server renders any size from `baseUrl` (`=wW-hH`, `=c` crop, `=d` original
  bytes with Exif minus location); base URLs valid 60 min. Thumbnails are server-made.
  https://developers.google.com/photos/library/guides/access-media-items
  (Internal app scheduling is not public.)
- **Immich (server + mobile)**: server makes "Small - thumbnails (webp)" for timeline/album grids
  and "Large - previews" (1440p default, 1080p/720p optional) for single view and ML.
  https://docs.immich.app/administration/system-settings
  Mobile (`main`): grid tiles use `RemoteImageProvider.thumbnail` (thumbnail URL); request is
  cancelled `onLastListenerRemoved` (tile disposed / scrolled away), down to `URLSessionDataTask`
  cancel and a native decode-cancel flag. Full viewer: thumbnail → preview → original only when
  the `loadOriginal` setting is on (always original for animated). Native decode queue:
  `OperationQueue`, QoS `.userInitiated`, `maxConcurrentOperationCount = 2 × active cores`.
  Local (PhotoKit) thumbnails use `isNetworkAccessAllowed = true`, `.highQualityFormat`.
  https://github.com/immich-app/immich/blob/main/mobile/lib/presentation/widgets/images/remote_image_provider.dart ,
  https://github.com/immich-app/immich/blob/main/mobile/ios/Runner/Images/RemoteImagesImpl.swift ,
  https://github.com/immich-app/immich/blob/main/mobile/ios/Runner/Images/ImageProcessing.swift
- **Lightroom**: smart previews are lossy DNG, 2560 px long edge (helpx page; numbers confirmed
  by forum experts). https://helpx.adobe.com/lightroom-classic/desktop/viewing-photos/lightroom-smart-previews.html
  Lightroom (cloud) keeps originals in Adobe cloud and pushes proxies/smart previews to devices
  as needed; Lightroom Classic syncs only smart previews to the cloud (forum:
  https://community.adobe.com/t5/lightroom-ecosystem-cloud-based-discussions/local-copy-smart-preview-vs-original/m-p/9433745).
  Lightroom Classic builds its own previews from originals on local/attached disks (inference:
  it has no server derivative to fall back on for a cloud-only placeholder; helpx import pages
  returned 403 and were not read).

**Answer to the key question**: every cloud-native system found (iCloud Photos, Google Photos,
Immich, Lightroom cloud) serves grid thumbnails from server-made derivatives and never needs the
original for a grid tile; originals download only on explicit demand (viewer with a setting,
edit, export). The OS hook for third-party sync folders is `NSFileProviderThumbnailing`, and its
coverage by specific providers is unknown.

## 5. Pattern names and mechanisms seen
- **Viewport-driven priority with monotone boost** (Chrome): priority recomputed after layout;
  only raised, never lowered, to avoid churn; no cancellation of off-screen in-flight fetches.
- **Cancel on disappear** (UIKit `cancelPrefetchingForItemsAt`, Glide target reuse, Immich
  `onLastListenerRemoved`, Nuke last-subscriber-leaves cancel, PhotoKit `stopCachingImages`).
- **Separate prefetch lane at lower priority** (Nuke `.low` + max 2; SDWebImage LowPriority + 3;
  Fresco low-pri queue + own cap; RFC 9218 `u=7` background).
- **Reserve capacity for foreground** (Nuke `reservedTaskCount = 3` of 6; Fresco separate
  hi/low outstanding caps; Chrome tight mode limits sub-High requests to 2 while
  render-critical work is pending; Chrome delayable cap 6/host, 10/client).
- **LIFO for visible work** (Fresco `isHiPriFifo = false`; SDWebImage LIFO execution order):
  newest-requested (most recently scrolled-to) first, so a fast fling serves where the user stopped.
- **Priority bump on promotion / coalescing** (Nuke max-of-subscribers; RFC 9218 PRIORITY_UPDATE;
  Chrome `DidChangePriority`; Fresco re-enqueue on priority change).
- **Bounded preheat window with hysteresis** (Apple sample: ±0.5 screen, update after 1/3 screen
  of movement; Glide `maxPreload` 2–3 rows; Chrome lazy 1250/2500 px).
- **Adaptive prefetch** (UIKit: no prefetch during continuous fast scrolling).
- **Progressive / placeholder rendering** (PhotoKit opportunistic degraded-then-final; Immich
  thumbhash → thumbnail → preview → original; Nuke progressive decoding option).
- **Size-matched derivative ladder** (iCloud Thumb/Med/Large/Full; Immich thumbnail/preview;
  Lightroom 256 px JPEG thumb + 2560 px smart preview; Google `=w-h`).
