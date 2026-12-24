# Evicting originals Otos downloaded

Date: 2026-12-23. What is known about returning a downloaded original to the cloud, read
together from earlier notes, and a probe of what they left open. The probe ran on one file of
random bytes in a folder of its own at the root of a OneDrive account, outside any library, and
removed both.

## Known before

- `FileManager.evictUbiquitousItem(at:)` makes OneDrive files cloud-only from an ordinary
  process, though Apple documents it for iCloud: 117 of 117 and then 149 files, each confirmed
  (`SF_DATALESS`, 0 bytes) (`2026-11-28-on-screen-download-scheduling.md`).
- The `NSFileProviderManager` call fails for an app that is not the provider (ADR 0008).
- Eviction keeps the file's inode, size, birth time and modification date
  (`2026-10-25-cloud-drives.md`).
- macOS evicts uploaded, idle files itself, only under disk pressure and only up to its goal
  (`2026-10-25-library-storage-and-previews.md`).

## Probe

| The file is | Result |
| --- | --- |
| written, not yet uploaded | refused: `NSFileProviderErrorDomain` -2008 (not evictable) |
| reported uploaded, moments before | refused the same way for 6–16 s, then evicted |
| downloaded, open in a program | refused: `EBUSY` |
| downloaded, read, closed | evicted on the first try, in 0.3 s and 2.9 s |
| downloaded, developed with `CIRAWFilter`, the program still running | evicted on the first try, 3 of 3, in 0.03–0.12 s |
| changed a moment ago | refused: -2008 |
| changed, then evicted 4 s later | evicted; the first read after it returned 0 bytes, and a read 8 s later the changed file, whole |

Two runs of 30 MB, one of 4 MB and one of a small synthetic DNG, on one account. Other providers are unmeasured.

`ubiquitousItemIsUploaded` said yes right after a change, while the provider still refused: it
is no proof that a file is uploaded. The provider's own refusal is.

## Conclusions

- A file downloaded, read and closed can be evicted at once. The provider refuses what would
  lose bytes.
- No file was lost, but a file evicted right after a change can read as empty for a moment. A
  file changed since it was downloaded is therefore never evicted.
- The call blocks for up to seconds, so it runs off the cooperative pool.
