# The sandbox library's volume and the process that serves it

Date: 2026-12-07. Issue #5: on GitHub's `xcode-27` runner, the app capture's library volume
(`script/sandbox-library.sh`) vanished in the middle of a walk. The capture then failed with
`op=appCapture phase=libraryVolume mounted=false files=0`.

## The occurrences

- Seven times in shard 3's capture: runs 46109184512, 46115028966, 46225234287,
  46234561928, 46304930939 and 46329555121, and twice in run 47775993353 (attempt 1 in the
  light pass, attempt 2 in the dark pass).
- Each time at the Edit view, the walk's last. The first `op=file.status phase=lstatFailed
  errno=2` for the selected original came 1.0–2.4 s after the walk selected it.
- None of the PRs touched the capture, the volume or the sandbox library. The build and the
  tests had passed on that shard.
- Otos logged no eject, trash or move in any of them.

## The runner's memory

Run 47775993353's failing launch (attempt 1, light) sampled the machine through the whole walk:

- at launch: `op=system.pressure level=normal availablePercent=67`, `swapUsedMB=0`,
  `freeMB=121`, `compressorMB=964`;
- at the Edit view: `freeMB` between 74 and 164, `compressorMB` up to 1,095, Otos at 340 MB.

Free pages were few, but the system reported no memory pressure, so these figures do not
point to the kernel ending processes for memory.

## What serves a disk image's volume

Measured on macOS 27 (a 64 MB APFS image in a scratch folder; `hdiutil info -plist` names the
serving process as `hdid-pid`):

| image | attached by | served by | runs as |
| --- | --- | --- | --- |
| sparse image (`-type SPARSE`), the sandbox library's format until now | `diskutil image attach` | `diskimages-helper`, one per image, parent `launchd` | the account's own user |
| sparse image | `hdiutil attach` | `diskimages-helper` | the account's own user |
| read/write UDIF | `hdiutil attach` | `diskimages-helper` | the account's own user |
| read/write UDIF | `diskutil image attach` | `diskimagesiod` | `_diskimagesiod` |
| sparse bundle (`-type SPARSEBUNDLE`) | `diskutil image attach` | `diskimagesiod` | `_diskimagesiod` |

- **When the server ends:** killing the `diskimages-helper` that held a scratch sparse image
  unmounted its volume at once, with no unmount or eject asked for.
- **`diskimagesiod`:** a launchd daemon whose plist
  (`/System/Library/LaunchDaemons/com.apple.diskimagesiod.plist`) sets `ProcessType`
  `Interactive`: launchd.plist(5) says such jobs run "with the same resource limitations as
  apps".
- **`diskimages-helper`:** not a launchd job (`launchctl print pid/<pid>` lists only its
  jetsam coalition), a plain process of the account.
- **Size:** a sparse bundle grows only as it is written: a 300 GB bundle took 31 MB on disk
  when made.

## The eighth occurrence: an eject request

PR #85's run 47784056852, light pass, came after the library moved to a sparse bundle served
by `diskimagesiod` (below). The volume was lost again, and this time the new record showed how
(`volume-events-light.txt`):

- 09:01:45.46: `create` finished (`server=diskimagesiod`); the app launched 0.1 s later.
- 09:01:58.220: Disk Arbitration queued an unmount of a volume (`options = 0x00000000`) for
  a requester it logs only as `<private>`. It asked about 25 registered approval clients,
  and every one approved.
- 09:02:08.312: that unmount finished. At 09:02:08.390 came an unmount of the whole disk
  (`options = 0x00000001`), then at 09:02:08.518 an eject.
- 09:02:08.761: `diskimagesiod` logged `DiskImageSparseBundle::on_eject … Sparse bundle
  ejected`, and its IO daemon for the disk shut down.
- No kernel kill (`kills=0`), and Otos logged no eject (`op=catalog.removable.eject` is absent;
  the library is not a removable source).

The walk was on its first view, Library, at the time. Its visible tiles fell from 38 to 5
between 09:01:57 and 09:02:00. The Edit view, selected at 09:02:15, is only where the loss
first shows: the other views draw stored thumbnails, and Edit is the first to read an
original's bytes. That explains why every occurrence surfaced at Edit.

The request's shape matches none of the tools alone, on a scratch sparse bundle on macOS 27
(Disk Arbitration's queued solicitations):

| command | solicitations |
| --- | --- |
| `diskutil eject <mount>` or `<disk>` | unmount `0x0`, eject, eject |
| `hdiutil detach <mount>` | unmount `0x1` four times, eject |
| `diskutil unmount <mount>` | unmount `0x0` |
| the runner's | unmount `0x0`; 10 s later unmount `0x1`, eject |

## The ninth occurrence: the simulator's disk image daemon (2026-12-13)

PR #95's run 49052928563, dark pass, Library view. The record named the requester
(`volume-events-dark.txt`):

- 01:59:46–01:59:50: `simdiskimaged`, CoreSimulator's root daemon, tried three times to unmount
  the watchOS runtime at `/Library/Developer/CoreSimulator/Volumes/watchOS_24R362`, and failed.
- 01:59:52.639: `simdiskimaged` logged `Ejecting disk15`.
- 01:59:53.07: the kernel unmounted volume `OtosTourLibrary` (`disk16s1`, the APFS container
  on `disk15`).
- 01:59:53.288: `diskimagesiod` logged that its IO daemon of `disk15` was shutting down: the
  library's sparse bundle.
- It then went on to the tvOS runtime and `disk7`.

So the daemon, unloading a watchOS runtime, ejected the disk that served the library. That the
number was one the runtime had held before and macOS had given to the library since is an
inference: nothing recorded what `disk15` was before this launch.

`script/app-capture.sh` therefore pauses `simdiskimaged` (`SIGSTOP`) while it runs on GitHub's
runner and resumes it at the end. It prints `op=appCapture phase=simulatorDaemon pid= state=`,
where a state starting with `T` is paused. A lost volume's `phase=volumeEvents` line counts
`simulatorEjects=`. Rejected:

- Ending the daemon: launchd starts it again on the next request.
- Making the volume again after a loss: the app would be walking a library that had vanished.

## What is established, and what is not

- **Established:** the volume is taken by a Disk Arbitration unmount and eject that another
  process asks for, outside Otos. A dying server is ruled out: the eighth loss came with the
  volume served by `diskimagesiod`, and its server logged an eject.
- **Established:** the loss happens well before the Edit view: in the eighth, 17 s before.
- **Established:** in the ninth, `simdiskimaged` asked. The eighth has the same shape, but its
  record kept no line from that daemon, so its requester stays unproven.
- Every launch of the capture runs a watch over the library's volume
  (`volume-watch-<appearance>.txt`). It records each `diskutil`, `hdiutil` or `umount` process
  with its parents, and the whole process list when the volume goes. A failed walk prints
  `op=appCapture phase=volumeWatch requesters= lost= path=` and the requesters' lines.
  `volume-events-<appearance>.txt` keeps any other process's lines about an unmount or an eject.

## The library's volume

- `sandbox-library.sh create` makes a sparse bundle, which `diskutil image attach` serves from
  `diskimagesiod`, so the volume's life is not tied to a plain process of the account.
- `create` reads the serving process from `hdiutil info` and refuses a volume served by a
  process of the account's own user, or by one it cannot find
  (`reason=volumeServedByAccountProcess` / `reason=volumeServerUnknown`). Its finish line
  names the server (`server=diskimagesiod serverUid=` the daemon's).
- Neither change prevents the losses: the eighth came after both.

`OtosTests/DiskImageTestSupport.swift` and `script/synthetic-card.sh` still attach their images
with `hdiutil attach`, so a `diskimages-helper` serves them.
