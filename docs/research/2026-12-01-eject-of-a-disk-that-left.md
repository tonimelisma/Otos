# An eject retry refused with 0xF8DA0003 (2026-12-01)

## What failed

On GitHub's `xcode-27` runner, `DiskEjectorLiveDiskImageTests/aHeldVolumeIsBusyAndAReleasedOneEjects`
failed twice in one day on PR #64's shard 1 (jobs 142430735302 and 142438435016):
`outcome == .ejected`, got `.refused(status: -119930877)`. Each run took about 26 s, so it went
through `ejectBusyRetryDelays`: a busy answer, then a retry.

## Decoding the status

-119930877 is 0xF8DA0003. `DADissenter.h` (macOS 27 SDK) defines it as
`kDAReturnBadArgument = err_local | err_local_diskarbitration | 0x03`.

diskarbitrationd's `_DAServerSessionQueueRequest` (apple-oss-distributions/DiskArbitration
535.120.1, `diskarbitrationd/DAServer.c`) starts from `status = kDAReturnBadArgument`. It
replaces that only when the session exists **and** `DADiskListGetDisk(_argument0)` finds the
disk by its BSD name. Otos's session lives for the whole Eject (`DiskEjector.Ejection`), and its
whole-disk request takes no other argument that could be bad. So the answer means the whole
disk DiskArbitration resolved on the first attempt was no longer listed when the retry asked.
The disk had left between the attempts.

## Reproduced

A volume is held so the first attempt is refused busy (and resolves the disk). The file is
closed, the image is detached, and the same Ejection is asked again. On a Mac, every time:

```
op=disk.eject phase=refused outcome=busy status=0xc010 step=unmount volume=/Volumes/OtosE7CC72F/
op=disk.eject phase=refused outcome=refused(status: -119930877) status=0xf8da0003 step=unmount volume=/Volumes/OtosE7CC72F/
```

On the runner the disk left by itself between the attempts. The CI log doesn't keep the
unified log, so which actor removed it is not recorded: possibly the eject request a client
had dissented from, completing anyway, or the image helper detaching. It doesn't change the
answer: a disk that is no longer listed has nothing left to eject.

## Change

`DiskEjector` asks DiskArbitration whether the whole disk is still listed
(`DADiskCopyDescription`) whenever a request is refused. If it isn't, the outcome is `.ejected`,
logged as `op=disk.eject phase=gone`. Every refusal now also logs DiskArbitration's status
string, the disk's BSD name and whether it is still listed.

## Sources

- `DiskArbitration.framework/Headers/DADissenter.h`, macOS 27 SDK.
- apple-oss-distributions/DiskArbitration, `diskarbitrationd/DAServer.c`, `_DAServerSessionQueueRequest`.
- CI jobs 142430735302 and 142438435016 (`op=test.failure`).
