# File Provider: thumbnails without downloading, download control, OneDrive concurrency

Date: 2026-11-28. Research only: web sources, the macOS 27.2 SDK headers, and a read-only look at the
installed OneDrive app bundle (`OneDrive File Provider.appex`, version 26.213.1101). Nothing was
downloaded, and no file in the OneDrive folder was opened or read.

This builds on the earlier notes and does not repeat them:
- 2026-07-14: `startDownloadingUbiquitousItem` has no priority, ordering or handle.
- 2026-10-23: a vnode attribute event marks the moment `SF_DATALESS` clears.
- 2026-11-26: a coordinated read downloads the file before its accessor runs, `cancel()` frees
  the waiter only, and `NSFileProviderManager` refuses another vendor's domain (-2001, -2014).

Tags: **[D]** documented by Apple or Microsoft (docs, SDK header, a DTS or Apple engineer post).
**[B]** read from the installed OneDrive bundle: its Info.plist, or strings and symbols in its
binary. That shows what the code contains, not how it behaves. **[F]** a third-party or forum
report. **[I]** inferred. **[M]** has to be measured on the Mac.

## 1. Thumbnails without downloading

### What the File Provider API promises

- **[D]** `NSFileProviderThumbnailing.fetchThumbnails(for:requestedSize:perThumbnailCompletionHandler:completionHandler:)`,
  macOS 11+. The discussion says: "For local files, the system automatically provides
  thumbnails … However, the system can't generate thumbnails for remote items. Instead, it calls
  this method to request thumbnails for items stored on a remote sever. The system caches these
  thumbnails … based on the item's itemVersion."
  (<https://developer.apple.com/documentation/fileprovider/nsfileproviderthumbnailing/fetchthumbnails(for:requestedsize:perthumbnailcompletionhandler:completionhandler:)>)
- **[D]** What comes back:
  - Any image format ImageIO can read: JPEG for photos, PNG for graphics, JPEG 2000 for photos
    with transparency, and the format may differ per thumbnail.
  - Nil data with a nil error means the item has no thumbnail.
  - The system calls `cancel()` on the returned `Progress` when it no longer needs the thumbnails.
  - The cache is invalidated when `itemVersion.contentVersion` changes (SDK
    `NSFileProviderReplicatedExtension.h`).
  - `requestedSize` is a `CGSize` that the system chooses. Nothing documents the sizes it asks
    for or how a returned thumbnail is scaled.
- **[D]** An Apple engineer: "Those thumbnails will be used as the preview in Quick Look, when the
  item is not downloaded locally" (<https://developer.apple.com/forums/thread/700579>).
- **[F]** The system asks only for content types that Finder and Quick Look themselves preview.
  - PNG, JPEG and TIFF are requested; `.indd` and `.ai` never are
    (<https://developer.apple.com/forums/thread/729844>,
    <https://developer.apple.com/forums/thread/729800>).
  - **[I]** HEIC, the RAW formats ImageIO supports, and the video types AVFoundation supports
    should therefore qualify, since Quick Look thumbnails all of them locally.

### Does OneDrive implement it?

- **[B] Yes.** The extension's binary contains:
  - `NSFileProviderThumbnailing` and `fetchThumbnailsForItemIdentifiers:requestedSize:…`;
  - classes `MacboxFALThumbnailFetchConnection` and `DbfsMacboxFALThumbnailFetchConnection`;
  - fields `thumbnailBatchIdentifier` and `thumbnailRequestedSize`.

  So it batches thumbnail requests and serves them from Microsoft's service.
- **[D, Microsoft]** Files On-Demand for Mac: "See thumbnails of over 300 different file types even
  if you don't have the required application installed to open it"
  (<https://support.microsoft.com/en-au/onedrive/save-disk-space-with-onedrive-files-on-demand-for-mac>).
  - That claim is only possible with server thumbnails, so Finder does show thumbnails of
    online-only OneDrive files.
  - The page that fixes missing thumbnails says "No previews/thumbnails are available for PDFs
    or images larger than 100MB", and Finder needs medium-sized icons or larger
    (<https://support.microsoft.com/en-us/onedrive/fix-missing-thumbnails-in-onedrive>).
  - **[I]** The service makes no thumbnail for an image over 100 MB, so an online-only one shows
    no thumbnail.
- **[B]** OneDrive does **not** implement `NSFileProviderPartialContentFetching`: no
  `fetchPartialContents` symbol appears anywhere in `OneDrive.app` (section 2).

### Does QLThumbnailGenerator use the provider's thumbnail, or download the file?

**Not documented. This is the key question to measure [M].**

- **[D]** The documented paths are:
  - Apple says the system asks the provider for remote items. Thumbnail generation runs out of
    process, in `com.apple.quicklook.ThumbnailsAgent`; this Mac's log shows that agent taking
    XPC connections from client processes.
  - `QLThumbnailGenerator`'s iCloud section: "QuickLookThumbnailing downloads the thumbnail the
    next time you request a thumbnail for the file stored in iCloud … If a file is smaller than
    1 MB and of a common file type … QuickLookThumbnailing uses the actual file"
    (<https://developer.apple.com/documentation/quicklookthumbnailing/creating-quick-look-thumbnails-to-preview-files-in-your-app>).
    That describes iCloud's uploaded thumbnails, not a third-party provider.
  - WWDC19 session 719 on representation types: `.lowQualityThumbnail` "typically comes from a
    cached version of the thumbnail or possibly thumbnails embedded in the file itself", and the
    full `.thumbnail` "will take the longest" (<https://developer.apple.com/videos/play/wwdc2019/719/>).
  - Requests support `cancel(_:)`. There is no option that forbids materializing the file.
- **[I]** For a dataless OneDrive photo, `QLThumbnailGenerator` most likely gets OneDrive's
  thumbnail through ThumbnailsAgent, the same path Finder uses, without downloading the file. Two
  things support this:
  - Apple says the system "can't generate thumbnails for remote items" and asks the provider
    instead.
  - OneDrive implements that call.
- **[F, counter-evidence]** Some reports point the other way:
  - Howard Oakley: "Selecting a dataless file in the Finder and triggering regeneration of its
    thumbnail is a trivial method of forcing files to be materialised", and Quick Look
    re-downloads iCloud files he evicted (iCloud, 2023,
    <https://eclecticlight.co/2023/08/06/last-week-on-my-mac-are-we-ready-for-dataless-files/>).
  - A network-share developer reports Finder thumbnails download whole files. DTS answered only
    that a File Provider front end controls downloads (<https://developer.apple.com/forums/thread/757741>).
  - Both concern providers or volumes without (or before) provider thumbnails.
  - **[I]** Asking for `.thumbnail` alone, or setting `minimumDimension` above the size OneDrive
    serves, may make ThumbnailsAgent fall back to rendering the file locally, which would
    download it.
- **[I]** `setiopolicy_np(IOPOL_MATERIALIZE_DATALESS_FILES_OFF)` (TN3150,
  <https://developer.apple.com/documentation/technotes/tn3150-getting-ready-for-data-less-files>)
  protects only the thread or process that sets it, so it cannot stop ThumbnailsAgent from
  downloading.

**Measurement to run on the Mac [M].** It is read-only, but a positive result downloads the file,
so use one small dataless photo and one dataless video that the owner agrees to.

1. `lstat` the file and record `SF_DATALESS`.
2. Request a thumbnail with `QLThumbnailGenerator`:
   - representation types `.all`, `generateRepresentations(for:update:)`;
   - size 256×256 pt at the screen scale;
   - log each representation's type, pixel size and arrival time.
3. Watch for a download while it runs:
   - the vnode watcher from 2026-10-23 on the file;
   - `log stream --predicate 'process == "fileproviderd"'`, run unsandboxed (see the memory
     about the sandbox).
4. Afterwards, record `SF_DATALESS` and the allocated size (`du`).
5. Repeat with `.thumbnail` only and with a large `minimumDimension`. This shows whether a
   stricter request falls back to downloading.
6. Repeat on a 500 MB video. A second run, with nothing changed, measures how fast the cache
   answers.

Expected if the inference holds: a `.lowQualityThumbnail` or `.thumbnail` of a few hundred pixels
arrives in about a second, and `SF_DATALESS` is still set.

## 2. Download control

### Cancelling or pausing an issued download

- **[D]** `NSFileCoordinator.cancel()` frees only the waiter (2026-11-26 note).
- **[D]** Cancellation in the File Provider is the system's to make:
  - When the system no longer needs a fetch it cancels the extension's `Progress`.
    `fetchPartialContents`: "If the user cancels the operation, the system calls the progress
    item's cancellationHandler"
    (<https://developer.apple.com/documentation/fileprovider/nsfileproviderpartialcontentfetching/fetchpartialcontents(for:version:request:minimalrange:aligningto:options:completionhandler:)>).
  - No public client API reaches that `Progress` from another app.
  - **[I]** Finder's download progress, which the user can cancel, is a system-published
    `Progress`. Whether `Progress.addSubscriber(forFileURL:)` lets an unsandboxed app observe it,
    or cancel it, is undocumented for File Provider downloads [M].
- **[D]** `FileManager.evictUbiquitousItem(at:)`:
  - It "Removes the local copy" (SDK `NSFileManager.h`).
  - The provider-side `evictItem` fails with `EBUSY` while the file has open descriptors.
  - Nothing says it cancels a download in flight [M]. OneDrive sets
    `NSExtensionFileProviderAllowsUserControlledEviction = false` **[B]**; what that changes for
    `evictUbiquitousItem` is unknown [M].
- **[D]** `FileManager.pauseSyncForUbiquitousItem(at:completionHandler:)` exists. It is meant for
  pausing sync while a document is edited, not for pausing a download, and its effect on a
  third-party provider's fetch is unknown [M].
- **Conclusion [I]:** Otos cannot reliably cancel or pause a OneDrive download it started. It
  controls only what it issues next. The 2026-07-14 decision stands: order before submitting.

### Priority hints

- **[D]** No public priority exists:
  - `NSFileProviderRequest` carries `isSystemRequest`, `isFileViewerRequest` and a
    `requestingExecutable` that is nil unless an MDM profile is installed (SDK
    `NSFileProviderRequest.h`).
  - None of these is a priority.
  - `NSURLUbiquitousItemDownloadRequestedKey` (macOS 10.10+) is read-only status. It is not a
    hint, and it is unreliable for third-party providers (2026-11-26 note).
- **[D]** `NSFileProviderManager.requestDownloadForItem(withIdentifier:requestedRange:)`,
  macOS 13+:
  - It "Request[s] that the system schedule a download … The system will then call
    -fetchContentsForItemWithIdentifier at the earliest convenient time."
  - A range makes the system call `fetchPartialContents` instead (SDK `NSFileProviderManager.h`).
  - It is meant for the provider's own app (the header calls it the way "the provider" forces a
    download), and Otos cannot get a manager for OneDrive's domain (-2001/-2014, earlier note).
- **[B]** OneDrive has its own menu action, `com.microsoft.OneDrive.FileProviderActions.PrioritizeSync`
  ("Prioritize sync"):
  - It is a Finder context-menu action, shown only when the domain sets `showPrioritizeSync`.
  - Nothing documents it as a public interface.
  - **[I]** It most likely applies to uploads. Its behavior is unknown.

### Partial or range downloads (embedded JPEG, first video frame)

- **[D]** "To trigger a partial download, an app must use POSIX read operations to read part of
  the file. If you clone the entire file, or read the file using file coordination, the system
  requests the entire file." It works only if the provider adopts
  `NSFileProviderPartialContentFetching` (macOS 12.3+); otherwise "the system defaults to
  fetchContents" (<https://developer.apple.com/documentation/fileprovider/nsfileproviderpartialcontentfetching>).
- **[B]** OneDrive does not adopt it.
- **[I]** So a `pread` of the first 256 KB of a dataless OneDrive RAW or HEIC:
  - downloads the whole file;
  - blocks that read until the download finishes, with no timeout (xnu, 2026-11-26 note);
  - gains nothing over a full request.

  ImageIO and AVFoundation reads of the header have the same effect. Range reads are not a way
  to read an embedded preview or a first frame on OneDrive [M: one `pread` timing on a 500 MB
  video would confirm it].
- **[F]** Even with providers that implement it, apps report that `fetchPartialContents` is hard
  to trigger (<https://developer.apple.com/forums/thread/761182>).

### Which apps may download

- **[D]** A provider can refuse downloads to named processes:
  - The user-defaults key is `NSFileProviderExtensionNonMaterializingProcessNames`; the check
    covers POSIX reads (macOS 11+) and coordinated reads (macOS 11.4+).
  - OneDrive drives it from the admin setting `HydrationDisallowedApps`
    (<https://learn.microsoft.com/en-us/sharepoint/deploy-and-configure-on-macos>). **[B]** The
    binary's `FileProviderServiceSourceConfig updateAppBlockList:` writes that key.
- **[I]** The setting cannot help Otos:
  - It changes the user's OneDrive configuration.
  - It blocks every download Otos makes, including those Otos needs.

## 3. Does OneDrive throttle or serialize downloads?

- **[D, Apple]** The system bounds each domain's downloads:
  - concurrent `fetchContents` calls are capped by `NSExtensionFileProviderDownloadPipelineDepth`,
    1–128, honored since macOS 11 (SDK `NSFileProviderReplicatedExtension.h`);
  - once the cap is reached, "the system will not schedule additional operations … until at
    least one of the running operation has completed."
- **[B]** OneDrive sets `NSExtensionFileProviderDownloadPipelineDepth = 128` (and 128 for uploads
  and metadata-only uploads). The system therefore lets up to 128 OneDrive fetches run at once.
  - **[I]** That cap is per domain. The system does not serialize OneDrive downloads.
  - **[I]** The 36 s stall behind a 500 MB video is not a system cap. It comes from contention for
    bandwidth inside OneDrive or the network, or from OneDrive's own scheduler, which nothing
    documents [M].
- **[D, Microsoft]** There is no documented download concurrency.
  - The only documented limit is `DownloadBandwidthLimited`, a throughput cap of 50–100,000 KB/s
    that is off by default (same deploy page).
  - `MinDiskSpaceLimitInMB` stops downloads when free space falls below its value.
- **[F]** Users report large OneDrive downloads on the Mac that "either [take] forever or not
  finishing at all"
  (<https://techcommunity.microsoft.com/blog/onedriveblog/updates-to-files-on-demand-on-macos/3207503>).
  A Cyberduck user (not OneDrive's client) was throttled after a few thousand files.
- **[M]** To measure: issue *n* = 1, 2, 4 and 8 parallel requests for small dataless photos, with
  and without one large video in flight, and record the time to the `SF_DATALESS` clear for each.
  This shows whether a large transfer delays small ones (a FIFO queue or shared bandwidth) or only
  slows them.

## 4. The Graph API as an alternative source of thumbnails (noted only)

- **[D]** Graph's thumbnail endpoints
  (<https://learn.microsoft.com/en-us/graph/api/driveitem-list-thumbnails>):
  - The calls: `GET /me/drive/items/{id}/thumbnails`, and `…/children?$expand=thumbnails` to
    batch a folder. The `$expand` batching does not work on OneDrive for Business.
  - Standard sizes: small 96, medium 176, large 800 px on the long edge, plus square crops.
    Custom sizes are requested as `c{w}x{h}` or `c{w}x{h}_crop`.
  - The content URL is a redirect. URLs are cache-safe and change when the item changes.
  - Permission: delegated `Files.Read`.
  - `originalOrientation=true` is supported on OneDrive Personal only.
- **Trade-offs [I]:**
  - Otos would need a Microsoft account sign-in and token storage.
  - It would need its own map from paths to drive items, which is a second source of identity
    beside the path.
  - It would be a new network dependency, which needs an ADR.
  - It conflicts with "the filesystem is the source of truth", since an item could change on the
    server before the local placeholder does.
  - It is very likely the same service that backs OneDrive's `fetchThumbnails`, so it adds
    nothing if `QLThumbnailGenerator` already reaches it through the system.

## What follows for Otos

1. If the section 1 measurement shows `QLThumbnailGenerator` returning OneDrive's thumbnail with
   the file still dataless, grid thumbnails for cloud-only items come from Quick Look.
   - They would not need a download.
   - They would be cancellable through `QLThumbnailGenerator.cancel(_:)`.
   - Each would be about one round trip and a few tens of KB.
   - The materialization coordinator would then serve only loupe, edit, hand-off and enrichment.
2. No public interface cancels, pauses or reprioritizes a OneDrive download once issued, and range
   reads download the whole file. Otos's only levers are what it requests and when: a large video
   should not be requested while interactive work waits.
3. OneDrive allows 128 concurrent fetches. Any limit Otos needs has to come from Otos's own
   admission, set from measurement 3.
