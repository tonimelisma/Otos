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
  unmounted its volume at once, with no unmount or eject asked for. That matches every
  occurrence: the volume gone with its files, and no eject from Otos.
- **`diskimagesiod`:** a launchd daemon whose plist
  (`/System/Library/LaunchDaemons/com.apple.diskimagesiod.plist`) sets `ProcessType`
  `Interactive`: launchd.plist(5) says such jobs run "with the same resource limitations as
  apps".
- **`diskimages-helper`:** not a launchd job (`launchctl print pid/<pid>` lists only its
  jetsam coalition), a plain process of the account.
- **Size:** a sparse bundle grows only as it is written: a 300 GB bundle took 31 MB on disk
  when made.

## What is established, and what is not

- **Established:** the library's volume lasts only as long as a process of the account's own
  user, and that process's end takes the volume with it, ejected by nobody.
- **Not established:** that this process ended on the runner, or what ended it. The runner's
  unified log goes with the runner, and the capture recorded nothing outside Otos. From now on
  a failed walk writes beside the captures, for its launch:
  - the kernel's `memorystatus: killing` lines;
  - the disk image servers' own lines;
  - Disk Arbitration's unmount and eject requests.

  It counts them in `op=appCapture phase=volumeEvents kills= diskImageServerLines=
  unmountRequests= path=`, so a volume lost again names its actor.

## The change

- `sandbox-library.sh create` makes a sparse bundle, which `diskutil image attach` serves from
  `diskimagesiod`.
- `create` reads the serving process from `hdiutil info` and refuses a volume served by a
  process of the account's own user, or by one it cannot find
  (`reason=volumeServedByAccountProcess` / `reason=volumeServerUnknown`). Its finish line
  names the server (`server=diskimagesiod serverUid=` the daemon's).
- Before the change, `create` with that check refused the sparse image:
  `reason=volumeServedByAccountProcess server=diskimages-helper`. After it, `create` finished
  with `server=diskimagesiod`.

`OtosTests/DiskImageTestSupport.swift` and `script/synthetic-card.sh` still attach their images
with `hdiutil attach`, so a `diskimages-helper` serves them. Their images live for one test or
one manual probe, and none has been lost.
