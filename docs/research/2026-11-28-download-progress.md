# Showing a pane's download progress — 2026-11-28

## Question

A 10.5 s 4K video from an Immich account sat in the loupe for 25 s with its poster and a
spinner the user could not see, then its player appeared. The questions were why, what the
wait can honestly say, and whether streaming would remove the wait.

## Method

- The installed app's unified log for the visit (`op=materialization.request`,
  `op=video.decode`), read post hoc.
- The installed app's catalog, read with `sqlite3 -readonly … ?mode=ro`: every copy of the
  clip, the mirror pairing, and the bitrate of every Immich video (`byte_size * 8 /
  duration_seconds`).
- A crop of the user's screenshot at the pane's center.
- Two Swift probes against a local `python3 -m http.server` serving 60 MB, compiled with
  `swiftc -swift-version 6` on macOS 27.

## Findings

- **The wait was the whole download.** `VideoPreviewLoader` builds no player until
  `ensureLocal` has the original on disk; the clip's 134.4 MB took 24.8 s
  (`providerMs=24769`), about 43 Mbit/s. The player and its play bar appeared 35 ms later.
- **No other copy.** The catalog holds the clip only in the Immich account; the cloud-folder
  library mirrored for that account holds September 2026 onward. Otos shows a library's copy
  ahead of an account's (ADR 0054), so a mirrored clip would have played locally.
- **The spinner was there, and invisible.** A dark gray system spinner with a dark shadow
  over a dark frame. Nothing said a download was running.
- **Leaving cancels, and for Immich discards.** Two earlier visits were cancelled after
  0.76 s and 0.61 s (`abandonedByLastWaiter`). A cloud folder's provider keeps downloading
  after Otos stops waiting; an Immich original is Otos's own transfer, so cancelling ends it
  and its bytes are gone. The owner wants that: a download no one needs stops.
- **Streaming would not make these clips start at once.** In a reference Immich library of
  about 150,000 items, 12,288 of its 18,314 videos (67%) exceed the measured 43 Mbit/s; the
  mean is 62 Mbit/s, this clip 102 Mbit/s. A clip that arrives slower than it plays must
  buffer before it can play through: this one about 14 s instead of 25 s. The owner chose download-first with an honest wait.
- **URLSession's async download reports no bytes to `didWriteData`.**
  `URLSession.download(for:delegate:)` with a task delegate implementing
  `URLSessionDownloadDelegate.urlSession(_:downloadTask:didWriteData:…)` received 0 calls
  over 60 MB. The same delegate's `urlSession(_:didCreateTask:)` is called with the task,
  and KVO on its `countOfBytesReceived` fired 240 times over 60 MB, with
  `countOfBytesExpectedToReceive` the `Content-Length`.
- **The first byte waits on the server.** In installed 1.0.18 a 134.4 MB Immich video
  downloaded in 43.3 s (`providerMs=43290`), yet the plate first read `About 19 minutes`,
  then `About 11 minutes`: the rate was the bytes received over the time since dispatch,
  which includes the server's wait before its first byte. Measured from the first counted
  byte instead (`TransferMeter`), the estimate is the link's.
- **A cloud folder's provider counts nothing Otos can read**
  (`docs/research/2026-09-01-onedrive-hydration-shape-and-latency.md`): only the size the
  catalog holds is known for its transfers.

## Conclusions

- The Immich client observes its download task from `didCreateTask` and reports bytes
  received and expected; `MaterializationCoordinator` keeps each in-flight transfer's latest
  count and publishes the transfers someone waits on (`transfers()`), coalesced to whole
  percents.
- The pane's wait becomes a material plate (DES-086): `Downloading`, the bar, and the bytes
  and time left at the transfer's measured rate; a cloud folder's transfer shows its size
  over an indeterminate bar; a wait with no download keeps a spinner, now on the plate.
