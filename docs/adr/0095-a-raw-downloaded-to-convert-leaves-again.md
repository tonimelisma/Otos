# 0095. A RAW downloaded to be converted leaves the Mac again

- Status: accepted
- Date: 2026-12-23

## Context and problem

Converting the RAWs of a cloud library (ADR 0089, ADR 0091) downloads each one. They are read
once, and stayed on the Mac until macOS evicted them under disk pressure, which it does late and
only up to its goal. A library's RAWs can weigh several times the free space, so a large
conversion filled the disk; each photo reached after that was then given up as a failure.
Serves MED-011, APP-118 and APP-120.

## Decision drivers

- A library larger than the disk can be converted in one command.
- No byte is ever lost, whatever another app or the provider does meanwhile.
- Nothing the person had on the Mac leaves it.
- Otos never downloads a file twice because it gave it back too early.

## Considered options

### Evict each RAW once its photo is decided (chosen)

- Good: at most the photos worked on, three, are here beyond what was here before.
- Bad: `evictUbiquitousItem` is documented for iCloud only; it works on OneDrive (research
  2026-12-23), and other providers are unmeasured.
- Failure modes: a refusal leaves the RAW here, as before this decision, and a full disk pauses
  the queue.

### Leave it to macOS

- Good: nothing to build.
- Bad: it frees up to its own goal and not while the provider is down, so the disk stays nearly
  full for as long as the conversion runs.

### Evict every download, enrichment's too

- Good: one rule.
- Bad: a photo looked at, then zoomed, is downloaded again; enrichment's downloads are bounded by
  the free-space floor already. Unmeasured, and nobody asked for it.

### Remember across a quit what was downloaded

- Bad: a table and its lifecycle for at most three files, which macOS may evict anyway.

## Decision

- **What leaves:** a RAW that was in the cloud alone when its conversion began and stays in the
  library. A RAW that was here stays; one going to the Trash goes there with its bytes, which the
  system Trash needs.
- **When:** once its photo is decided, converted or not, and its stored preview has been given the
  HDR only the original can give it (ENR-041). A RAW that still owes enrichment work stays, since
  enrichment would download it again. A paused photo's RAW stays for Resume.
- **The guard:** `MaterializationCoordinator`, which owns every download, owns this too. It
  evicts only the very file that was downloaded (inode, size and modification date), while nobody
  waits for it. The provider refuses a file not uploaded or open in a program. Status flags are not
  asked: "uploaded" is reported for a file just changed.
- **A refusal** is asked again after the next photo, never on a timer.
- **A full disk pauses the queue.** Before a RAW is downloaded there must be room above the
  free-space floor (ADR 0027) for it and its conversion. Without it, or when a write is refused for
  space, every wish is kept and the bar says why, with Resume. It was a failure of each photo before.

## Consequences

- Zooming into a RAW converted this way downloads it again, as before its conversion.
- Up to three RAWs may stay after a quit or a refusal, for macOS to evict.
- The sheet says the RAWs are downloaded a few at a time.

## Confirmation

- `RawVersionCoordinatorTests` (MED-011): six cloud RAWs leave and one local stays, never more
  than three here; a busy one is asked again; one for the Trash or owing enrichment stays; a full
  disk pauses with every wish kept.
- `MaterializationCoordinatorTests` (MED-011): a changed, open or already cloud-only file, and one
  outside a library.
- `op=original.evict` logs each outcome with its bytes, time and the provider's refusal.

## Retirement proof

macOS freeing a file as soon as the app that asked for it is done with it.

## Reversal plan

Remove the eviction from `RawVersionCoordinator` and `MaterializationCoordinator`. Nothing is
stored, so nothing migrates.
