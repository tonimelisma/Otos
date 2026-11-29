# Quick Look thumbnails of dataless files: pitfalls and trade-offs

Date: 2026-11-28. Research only: web sources, the macOS 27.2 SDK headers, Apple's documentation
JSON, the launchd plist of `com.apple.quicklook.ThumbnailsAgent`, strings in the system shared
cache (QuickLookThumbnailing code), and strings in the installed OneDrive bundle (26.213.1101).
No file in a cloud folder was opened, read or downloaded, and nothing on the system was changed.

Builds on [2026-11-28-file-provider-thumbnails-and-download-control.md](2026-11-28-file-provider-thumbnails-and-download-control.md) and does not repeat it. That note left open
whether Quick Look downloads a dataless file. The POC answered it for OneDrive. This note adds
the documented and binary evidence for why, and the remaining pitfalls.

Tags: **[D]** documented (Apple or Microsoft docs, SDK header). **[B]** read from a binary or plist
on this Mac: it shows what the code contains, not how it behaves. **[F]** forum or third-party
report. **[I]** inferred. **[M]** has to be measured.

## 0. Summary

- Quick Look does not materialize a dataless third-party File Provider file. It asks the provider
  and fails with `QLThumbnailError.noCloudThumbnail` when the provider has none. **[D]+[B]**
  - iCloud Drive is the exception: for common types under 1 MB, Quick Look uses the file itself.
    **[D]**
- The system caches provider thumbnails per item version and per requested size. It also keeps
  a negative cache of items the provider had no thumbnail for. CacheDelete can purge the cache.
  **[B]**
- Quick Look batches provider fetches and keeps its own queue. OneDrive has its own thumbnail
  request limiter and reports throttling. Neither is visible to Otos as anything but latency or
  an error. **[B]**
- The provider's image is a stand-in, not the photo:
  - nothing documents its color space, HDR, orientation, video frame or resampling;
  - OneDrive serves no thumbnail for images over 100 MB, Canon CR3, Fuji RAF and others;
  - a 2560 px result may be resampled rather than a true server render.

  Each of these needs one measurement. **[D]/[I]/[M]**

## 1. QLThumbnailGenerator behavior

### What happens for a dataless file

- **[D]** `QLThumbnailError.Code.noCloudThumbnail`: "The creation of a thumbnail for a remote file
  stored in a FileProvider extension such as iCloud or another cloud service failed. The request
  to generate a thumbnail failed because the remote file itself isn't available locally or
  couldn't be used to generate a thumbnail. QuickLookThumbnailing tried to download a thumbnail
  from the cloud service instead but no thumbnail was available in the cloud service, or an
  available thumbnail couldn't be downloaded."
  (<https://developer.apple.com/documentation/quicklookthumbnailing/qlthumbnailerror-swift.struct/code/nocloudthumbnail>)
  - So a missing provider thumbnail is an error, not a download.
- **[B]** QuickLookThumbnailing's log strings in the shared cache match this:
  - `File for %@ is not downloaded, trying genstore / download of the thumbnail`
  - `%@ is downloaded. Trying to generate a thumbnail locally` (Howard Oakley shows this line
    in a real log: <https://eclecticlight.co/2026/05/20/tackle-quicklook-problems/>)
  - `Hit error %@ during generation of thumbnail for %@, so trying genstore / download`
  - `Could not generate thumbnail for %@, and could not download a thumbnail either`
  - `No thumbnail in the cloud for %@` and `No thumbnail for %@: thumbnail download failed [%@]`
  - `Failed to generate a thumbnail for request %@ and thumbnail downloading is not allowed for
    this request`. Some requests forbid the thumbnail download. The condition is unknown (Low
    Data Mode? a private request flag?) **[M]**.
- **[I]** The materialized and dataless cases take different paths:
  - **materialized:** the thumbnail is generated locally from the bytes;
  - **dataless:** it is fetched from the provider.

  The same file can therefore give a different image before and after it is downloaded.
- **[D]** iCloud Drive exception: "If a file is smaller than 1 MB and of a common file type such
  as an image, a PDF, or a video, iCloud doesn't upload a thumbnail … Instead, QuickLookThumbnailing
  uses the actual file to create a thumbnail for you."
  (<https://developer.apple.com/documentation/quicklookthumbnailing/creating-quick-look-thumbnails-to-preview-files-in-your-app>)
  - **[I]** A dataless iCloud file under 1 MB is downloaded.
  - **[F]** Howard Oakley saw Finder thumbnails materialize evicted iCloud files on Sonoma
    (<https://eclecticlight.co/2023/11/21/icloud-drive-in-sonoma-fileprovider-and-eviction/>,
    <https://eclecticlight.co/2023/08/06/last-week-on-my-mac-are-we-ready-for-dataless-files/>).
  - **[M]** Whether larger dataless iCloud files stay dataless is unmeasured.

### Representation types, `minimumDimension`, `iconMode`

- **[D]** Header semantics (SDK `QLThumbnailGenerationRequest.h`):
  - `.icon`: the file-type icon.
  - `.lowQualityThumbnail`: "may come from a previously generated and cached copy or faster
    lower quality generation, not satisfying the parameters of the request".
  - `.thumbnail`: "satisfying the parameters of the request (either retrieved from the cache, or
    generated)".
  - The `noCachedThumbnail` error means a low-quality request found no cached thumbnail.
- **[D]** `minimumDimension`: "If set and it is not possible to generate thumbnails of
  minimumDimension for any of the requested … types, no thumbnail will be provided."
  - **[I]** Setting it to 1280 pt would turn a small provider image into an error instead of an
    upscale. That could be useful as an honesty check (section 2); it would not cause a download.
- **[D]** `iconMode` defaults to NO, which gives an undecorated thumbnail. Keep the default.
  `contentRect` (macOS 12+) gives the content area when decorated.
- **[F]** `.lowQualityThumbnail` alone stopped returning anything on macOS 15.2, even for a local
  JPEG; `.thumbnail` worked (<https://developer.apple.com/forums/thread/773377>, no Apple reply).
  - Requesting `.thumbnail` alone, as the POC does, avoids that path and still stays dataless
    on OneDrive.
- **[I]** "Satisfying the parameters of the request" may mean Quick Look resamples the
  provider's image to the requested size.
  - The POC's exact 1920×2560 at 1280 pt and 384×512 at 256 pt fit that reading.
  - Microsoft's server, by contrast, "may not exactly match the pixel dimensions" (section 2).

### Concurrency, queueing, throttling

- **[B]** Quick Look batches provider thumbnail downloads and keeps its own queue:
  - `Adding thumbnail-download to queue for request: %@`
  - `Dequeueing batch of %lu thumbnail downloads (%d downloads are in flight)`
  - `Draining the downloads queue because we have more than 10 thumbnails in queue`
  - The agent has `backgroundGenerationQueue` and `utilityGenerationQueue`.
- **[D]** Batching is native to the File Provider API: `fetchThumbnails(for: [identifiers],
  requestedSize:)` takes many items per call. The system cancels the call's `Progress` when it
  is "not needed anymore", and it expects an answer within "a few tens seconds" (SDK
  `NSFileProviderReplicatedExtension.h`).
- **[B]** OneDrive has its own limits on top:
  - `ThumbnailRequestLimiter`, a `Thumbnail Provider Worker Pool`, `thumbnailBatchIdentifier`;
  - `ThumbnailRequestThrottled`, `ThumbnailThrottled`, `ThumbnailRequestDropped`,
    `ThumbnailProviderKeyScenarioThrottled`.
- **[D]** No documented throttle, concurrency cap or rate exists for `QLThumbnailGenerator`.
  - Neither WWDC19 session 719 nor the reference says anything beyond "asynchronous" and
    "supports cancellation" (<https://developer.apple.com/videos/play/wwdc2019/719/>).
- **[I]** Pitfall: requests Otos submits sit in Quick Look's queue. The documented way to reorder
  them is to cancel them.
  - Submitting thousands at once hands ordering to Quick Look, likely FIFO by batch, and defeats
    viewport priority.
  - A cancelled request that is already inside a OneDrive batch may still be fetched.
  - Keep a small window in flight, fed from Otos's own priority order. The POC's 32 in 2.2 s
    suggests 16–32 [M].
- **[B]** `com.apple.quicklook.ThumbnailsAgent.plist` has `EnablePressuredExit = true`, so the
  agent can be killed under memory pressure. **[I]** In-flight requests then fail with an error,
  likely an XPC interruption, and Otos must treat that as retryable [M].

### Memory

- **[I]** Each `CGImage` at 1920×2560 RGBA8 is about 19.7 MB decoded. 32 such requests in flight
  hold about 630 MB in Otos for as long as the representations stay alive.
  - Encode the image to Otos's stored preview format at once and drop the representation.
  - Measure the real footprint: the transfer may be IOSurface-backed [M].
- **[D]** `saveBestRepresentation(for:to:as:)` writes the encoded thumbnail out of process. Apple
  aims it at memory-limited extensions; it avoids holding the decoded bitmap in Otos.
  - **[I]** Otos could call it to save a JPEG/HEIC straight into Application Support. Otos's own
    preview format and color handling then decide whether it fits.
- **[F]** Finder holds Gallery thumbnails in memory: about 1.5 GB per 100 large images, purged
  after 2–3 days unused (<https://eclecticlight.co/2023/12/20/the-finder-doesnt-leak-memory-but-fills-it-with-cached-thumbnails/>).
  This concerns Finder's process, not Otos's.

### Cancellation

- **[D]** `cancel(_:)` cancels a request. For the provider, the system calls `cancel()` on the
  `fetchThumbnails` `Progress` when the thumbnail is no longer needed. The header says the
  extension then completes with `NSUserCancelledError`.
- **[I]** Unknown whether one client cancel reaches OneDrive when the item shares a batch with
  items still wanted. The other items are still needed, so most likely it does not [M].
- **[D]** `QLThumbnailErrorRequestCancelled` is the error a cancelled request ends with.

### The on-disk cache and repeated requests

- **[B]** The cache now lives in
  `$(getconf DARWIN_USER_CACHE_DIR)com.apple.quicklook.ThumbnailsAgent/com.apple.QuickLook.thumbnailcache`.
  - Listing it fails with "Operation not permitted" (a protected vault; Oakley calls it a
    DataVault).
  - Otos cannot measure its size or clear it. `qlmanage -r cache` clears it for every app,
    which changes the user's system state.
- **[B]** Schema strings from the framework:
  - `thumbnails (file_id, size, icon_mode, hit_count, last_hit_date, width, height, bitmapFormat,
    bitmapdata_location, bitmapdata_length, …)`
  - `UNIQUE INDEX size ON thumbnails (file_id, size, icon_mode, badge_type, icon_variant,
    interpolation, externalGeneratorDataHash)`
  - files are keyed by `fileProviderId, itemId, version`.
  - **[I]** Each requested size is a separate cached entry. Requesting 256 pt and 1280 pt stores
    two bitmaps and fetches twice, unless Quick Look derives one from the other [M].
- **[B]** Negative cache:
  - the table `missing_remote_thumbnails (fileProviderId, itemId, version, date)`;
  - `-[_QLCacheThread addNoThumbnailIntoCache:]`;
  - a daily XPC activity `com.apple.quicklook.cloudThumbnailDatabaseCleanup` (Interval 86400) in
    the agent's launchd plist, and a `cloudthumbnails.db`.
  - **[I]** Once the provider reports no thumbnail for an item version, Quick Look likely answers
    later requests from the negative cache without asking again.
  - **[M]** Whether a *transient* failure, such as throttling, is also recorded as missing. If it
    is, a 429 burst could leave items without a thumbnail until the version changes or the daily
    cleanup runs.
- **[B]** The cache registers with CacheDelete:
  - the strings `#CacheDelete removing %lu thumbnails`, `computing purgeable space`;
  - the Mach service `com.apple.quicklook.ThumbnailsAgent.CacheDelete`;
  - an index on `last_hit_date`.

  The system purges it under disk pressure, least recently used first.
- **[D]** The cache is invalidated when `itemVersion.contentVersion` changes (SDK header).
- **[F]** A cache hit is about 0.1 ms, against about 0.1 s to generate a small local thumbnail
  (Oakley 2026).
- **[I]** Repeated requests at the same size for an unchanged item should not hit the network
  while the entry survives. After a purge they will.
  - Otos storing its own copy, which is the plan, is the right call; never rely on Quick Look's
    cache.
- **[I]** Side effect: prefetching 150,000 items at 2560 px fills a system cache Otos cannot see,
  possibly with uncompressed bitmaps (`bitmapdata_length`). That is up to about 20 MB per item
  if uncompressed.
  - CacheDelete reclaims it, and Finder's own thumbnails are purged along with it.
  - **[M]** Measure free disk space (`df`) before and after a batch of 100 requests at 1280 pt.

## 2. Is the provider image a faithful stand-in?

| Question | What is known | Tag |
|---|---|---|
| EXIF orientation | Graph rotates by default; `originalOrientation=true` (OneDrive Personal only) returns the unrotated image. The POC's portrait results suggest rotation is applied. Not known whether Quick Look rotates the provider's JPEG again if its EXIF tag survives. | D / M |
| Color space | Undocumented for OneDrive and for Quick Look. Server pipelines often convert to sRGB or drop ICC profiles; users report desaturated OneDrive renditions of P3 photos. | F / M |
| HDR / gain maps | Undocumented. **[I]** Server thumbnails are almost certainly SDR: the gain map is gone, so the provisional image is dimmer or flatter than Otos's own render. | I / M |
| Live Photos | OneDrive keeps Live Photos; sync clients show "a still photo" (<https://techcommunity.microsoft.com/blog/onedriveblog/live-photos-come-to-onedrive/1953452>). | D |
| HEIC/HEIF | Listed as supported for previews. | D |
| RAW | Supported: ARW, CR2, CRW, DNG, NEF, NRW, ORF, PEF, RW2, MEF, MRW. **CR3 and RAF are not listed**; users report missing CR3 thumbnails (<https://techcommunity.microsoft.com/discussions/onedriveforbusiness/thumbnails-not-workingshowing-for-new-cr3-files/3904418>). **[I]** A server RAW thumbnail is probably the camera's embedded JPEG, not a RAW render. | D / F / I |
| Size limit | No thumbnails or previews for images over 100 MB, about 12,000×8,000 px. Videos are not covered by that sentence. | D |
| Video poster frame | Undocumented. "Stream will autogenerate a thumbnail from the video's contents"; not every video uses its first frame. **[I]** It will differ from the frame Otos picks, so the tile changes when Otos renders. | D / F / I |
| Staleness | Quick Look's cache is invalidated by the provider's `contentVersion`; Graph thumbnail URLs "change if the item changes". Otos does not see `contentVersion`, so its provisional overlay must be invalidated on the change signals it does see: size, mtime, and the placeholder's attributes. | D / I |
| Real render or upscale | Graph's standard sizes are 96, 176 and 800 px; custom `c{w}x{h}` sizes are generated on request and "may not exactly match the pixel dimensions … a larger thumbnail may be returned". Nothing says whether 2560 is rendered from the original or upscaled from a cached rendition. | D / M |

Sources for the table:
- the supported-preview file types (<https://support.microsoft.com/en-us/office/file-types-supported-for-previewing-files-in-onedrive-sharepoint-and-teams-e054cd0f-8ef2-4ccb-937e-26e37419c5e4>);
- the 100 MB limit (<https://support.microsoft.com/en-us/onedrive/fix-missing-thumbnails-in-onedrive>);
- Graph thumbnails (<https://learn.microsoft.com/en-us/graph/api/driveitem-list-thumbnails>);
- video thumbnails (<https://support.microsoft.com/en-us/office/include-a-custom-thumbnail-for-your-video-or-audio-file-with-stream-on-sharepoint-b24f6c73-6496-44d4-bb31-bc0be3e61425>,
  <https://learn.microsoft.com/en-us/answers/questions/5298777/how-does-windows-microsoft-create-a-thumbnail-for>);
- color reports (<https://forums.windowscentral.com/ask-question/359904-onedrive-photos-washed-out-desaturated-why.html>).

**How to tell a real 2560 px render from an upscale [M]**, without downloading:

1. **Round-trip residual.** Downscale the returned image to 800 px long edge, upscale it back with
   Lanczos, and compute the PSNR against the returned image.
   - An upscale from 800 px gives a very high PSNR, above about 40 dB.
   - A real render of a detailed photo leaves a clear residual.
   - The radial FFT spectrum gives the same answer: no energy above 800/2560 of Nyquist means an
     upscale.
2. **Small original.** Request 1280 pt for a file whose original is known to be smaller, such as
   a 1600 px screenshot, from its catalog dimensions.
   - If 2560 px comes back, the pipeline upscales and the result is not evidence.
   - `minimumDimension` turns that case into an error.
3. **After Otos downloads the original**, compare the provisional image with Otos's own render at
   the same size (SSIM or ΔE). This one comparison also settles orientation, color space and HDR
   per format, and could become a standing check when a provisional image is replaced.

## 3. Other providers on macOS

| Provider | Supplies thumbnails for online-only files? | Tag |
|---|---|---|
| OneDrive | Yes. Implements `fetchThumbnails` (prior note); the POC confirms images arrive while files stay dataless. | B / measured |
| iCloud Drive | Thumbnails are uploaded for files ≥ 1 MB; under 1 MB "uses the actual file", so it downloads. Oakley saw evicted files materialize when Finder showed thumbnails. | D / F |
| Dropbox (File Provider) | Unclear. A moderator says online-only files have no local data to preview; staff acknowledged Finder previews of online-only files not working in Team accounts (<https://www.dropboxforum.com/t5/View-download-and-export/How-to-view-previews-of-online-only-files-on-desktop-like-how/m-p/678466>). | F |
| Google Drive for desktop | Google's own page says both "QuickLook previews only work for downloaded files" and "QuickLook previews work for all files, assuming you have an internet connection" (<https://support.google.com/drive/answer/12178485>). A user reports thumbnails for online-only files and no download from Quick Look (<https://www.googlecloudcommunity.com/gc/Workspace-Q-A/Issues-on-G-Drive-Desktop-after-upgrade-to-MacOS-Monterrey/m-p/537242>). | D (contradictory) / F |
| Box Drive | Since v2.40, "thumbnail preview of files … in Finder", macOS 13+, which implies `fetchThumbnails` (<https://support.box.com/hc/en-us/articles/32107024012435-Box-Drive-v2-40-Release-Notes>). Before that, thumbnails only for cached files. | D |
| Synology Drive | On-demand sync uses File Provider (macOS 12.3+). No evidence either way about Finder thumbnails for online-only files (<https://kb.synology.com/en-my/DSM/tutorial/What_is_On-demand_Sync>). | unknown |

- **[I]** The rule that generalizes: for any non-iCloud File Provider without thumbnails, Quick
  Look returns `noCloudThumbnail` (section 1), not a download.
  - iCloud is the one provider where a Quick Look request can download.
  - A cheap guard for every provider: `lstat` for `SF_DATALESS` before and after each Quick Look
    request on a cloud path. If a file materialized, log it and stop using Quick Look for that
    provider. That makes the invariant checked, not assumed.
- **[B]** Only the OneDrive and iCloud (plus Photos) File Provider extensions are installed on
  this Mac (`pluginkit`). The others cannot be measured here.

## 4. Rate limits at 150,000 thumbnails

- **[B]** Otos never talks to Microsoft. The chain is Otos → ThumbnailsAgent (batches) → OneDrive
  extension → OneDrive app (`ThumbnailRequestLimiter`, a worker pool, `GetThumbnailAPIUrl`,
  `GetThumbnailLinkForSPO`) → Microsoft's service.
  - OneDrive's own limiter and the server's throttling come first.
  - OneDrive handles `Retry-After` itself (`ThumbnailRequestThrottled`, `ContentDownloadThrottled`).
- **[D] OneDrive for Business / SharePoint:**
  - per-user limit: 3,000 requests per 5 minutes, shared by every app acting for the user;
  - excess requests get 429 or 503 with `Retry-After`;
  - sustained excess can block the app (<https://learn.microsoft.com/en-us/sharepoint/dev/general-development/how-to-avoid-getting-throttled-or-blocked-in-sharepoint-online>);
  - the page names "one user syncing a large amount of data across 10 machines" as a way to be
    throttled.
- **[I]** If each thumbnail is one request, 150,000 thumbnails need at least 250 minutes of the
  user's whole budget. The POC's rate of about 14.5 per second would exceed 10 per second within
  minutes.
  - Throttling is per user, so a thumbnail burst can also slow the user's OneDrive sync and
    uploads.
  - Batch endpoints count each sub-request separately (same page).
- **[F] OneDrive Personal:** no published numbers. `activityLimitReached` / 429 is documented as
  an error code, and consumer throttling is reported as load-dependent
  (<https://learn.microsoft.com/en-us/onedrive/developer/rest-api/concepts/errors>,
  <https://github.com/OneDrive/onedrive-api-docs/issues/1436>).
- **How it reaches Otos [I/M]:**
  - **slow completions:** while OneDrive waits out `Retry-After`;
  - **`noCloudThumbnail` errors:** "an available thumbnail couldn't be downloaded";
  - **dropped requests:** `ThumbnailRequestDropped`.

  Otos cannot see a 429 as such.
  - Treat `noCloudThumbnail` as "no provider image now". Mark the item for the download path
    only when the error repeats after a pause. Never retry in a tight loop.
  - The negative-cache question in section 1 decides whether a later retry even reaches OneDrive.
- **[M]** Measure a sustained run of a few thousand requests at a fixed window. Record the
  latency distribution and error codes over time, and the OneDrive app's log lines containing
  `Throttled`.

## 5. Privacy and terms

- **[I]** The path is the one Finder uses: Apple's public API and the user's own signed-in OneDrive
  client fetching the user's own files.
  - Otos holds no Microsoft credentials and calls no Microsoft endpoint.
  - The Microsoft Services Agreement forbids circumventing access restrictions and "impermissible
    scraping" (<https://www.microsoft.com/en/servicesagreement/upcoming>). Viewing one's own
    files through the vendor's client is not that.
  - The practical risk is throttling and slowing the user's sync, not the terms.
- **[B]** OneDrive's telemetry records thumbnail events (`DAU_ThumbnailRecorded`,
  `ThumbnailReport`, `Thumbnail.Caller`).
  - The requesting executable is nil unless an MDM profile is installed (prior note).
  - **[I]** Microsoft therefore sees volume and timing, attributed to the system rather than to
    Otos.
- **[D/F]** The Quick Look cache keeps previews of everything requested, outside Application
  Support and outside Otos's control.
  - Since Mojave it is locked away from other apps.
  - Earlier versions leaked previews and paths (<https://objective-see.org/blog/blog_0x30.html>).
  - Bulk 2560 px requests put a full-resolution-ish copy of the library into that cache, where
    it stays until purged. This does not break Otos's invariants: nothing is written to the
    user's files. It is worth stating in the ADR.

## 6. What follows for Otos (inferred)

1. **Grid tiles.** Request 256 pt `.thumbnail` for grid tiles.
   - Request 2560 px only for items the user is about to view, not as a whole-library prefetch.
     Each size is a separate fetch and cache entry, larger requests cost more against throttling,
     and the large image may be resampled anyway.
2. **In-flight window.** Keep a small in-flight window fed from Otos's own priority order, and
   cancel on scroll-away. Never hand Quick Look thousands of requests.
3. **Errors.** Treat `noCloudThumbnail` as an answer: no provider image, possibly a transient
   failure. Fall back to the download path per policy. Treat an XPC interruption or agent exit
   as retryable.
4. **Materialization guard.** Guard every Quick Look request on a cloud path with an
   `SF_DATALESS` check before and after it. Special-case iCloud Drive: under 1 MB it downloads.
5. **Provisional images.** Record that a stored image came from the provider, which provider,
   and at what size. Invalidate it on size or mtime change, and replace it when Otos renders the
   original. That is a newer thumbnail of the same asset, which the no-blank invariant allows.
6. **Open measurements, in order:**
   1. negative-cache behavior after a transient failure;
   2. render or upscale (section 2 test);
   3. color space, orientation and HDR against Otos's own render;
   4. disk growth of the Quick Look cache per 100 large requests;
   5. a sustained-rate run for throttling signals.
