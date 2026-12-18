# Capacity for important usage is 0 on every volume but the startup disk

Date: 2026-12-17. Question: a RAW conversion onto a mounted disk image with 14.8 GB free was
refused as out of space. What does `volumeAvailableCapacityForImportantUsage` report there, and
where else? `FreeSpaceFloor` (ADR 0027) reads it for every write.

## Method

A standalone Swift program on macOS 27.2 read, for one folder on each mounted volume,
`volumeAvailableCapacity`, `volumeAvailableCapacityForImportantUsage` and `statfs`'s
`f_bavail * f_bsize`. It wrote nothing.

## Findings

| volume | available | important usage | `statfs` |
|---|---:|---:|---:|
| startup disk (APFS, internal) | 17.6 GB | 69.1 GB | 17.6 GB |
| another volume of the startup container | 17.6 GB | 0 | 17.6 GB |
| disk image (APFS, sparse bundle) | 14.9 GB | 0 | 14.9 GB |
| simulator runtime image (APFS, read-only) | 0.5 GB | 0 | 0.5 GB |
| SMB share | 725.5 GB | 0 | 725.5 GB |

1. Off the startup disk the figure is 0, a value and not an error or `nil`, however much is free.
2. `volumeAvailableCapacity` and `statfs` agree on every volume.
3. On the startup disk the figure is the free bytes and what CacheDelete could purge, so it is
   the larger one.

## Conclusion

The larger of the figure and the volume's free count is right on all five: it keeps purgeable
space on the startup disk and reads the free bytes everywhere else (`VolumeCapacityHold`).
Taken alone, the figure made the floor refuse every write to a library on another volume.

## Limits

One Mac, one macOS version. No USB drive was attached; the volumes measured cover a local
APFS volume, a disk image and a network share.
