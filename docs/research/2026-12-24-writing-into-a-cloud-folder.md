# Writing slowly into a cloud folder

Date: 2026-12-24. Why a video copied from a slow card into a OneDrive folder timed out twice, and
what keeps a provider away from a file until it is whole. macOS 27.2, one OneDrive account;
random bytes in a folder of the probe's own, which each run removed. Other providers are
unmeasured.

## What was seen

An import of 191 items read from a card at about 0.6 MB/s. The 190 photos landed; the one video,
30.5 MB, failed after 10 MiB and again after 9 MiB, both times with `ETIMEDOUT` on the writing side
(`op=mediaOperation.transfer`). A third run copied it whole in 49 s.

## What happens to the file

A program wrote 1 MiB about every 1.6 s into a hidden file named as the import's staging files are,
several files at once.

| Moment | The writer's descriptor | The path |
| --- | --- | --- |
| before | one inode, no flags | the same inode |
| 4.8 s (three files), 4.9 and 8.1 s in another run | **`SF_DATALESS`**, the same inode | **another inode**, all bytes written so far |
| every later write | `ETIMEDOUT`, at once (under 10 ms) | a newly opened descriptor writes normally |
| 25 s later | still `ETIMEDOUT` | unchanged |

So the provider uploads the half-written file as it stands, puts a new file in its place and
evicts the old one, which the writer still has open. Nothing is slow and nothing recovers:
repeating the write, however long, cannot succeed. A failed write left the file offset where it was.
A file written in less than a few seconds is finished before the provider looks, which is why
photos rarely met this.

## What keeps the provider away

Two files each, 18 MiB over 18 s, all at once:

| The writer | Result |
| --- | --- |
| does nothing | both failed at 7.4 s |
| holds a coordinated write (`NSFileCoordinator`, `.forReplacing`) | both whole, on the inode they started with, uploaded within 1 s of being published |
| sets `com.apple.fileprovider.ignore#P`, removed after the rename | both whole, uploaded after |
| opens the path again after the failure | both whole, on another inode; one was swapped twice |

Granting the coordinated write took 13 ms for a new file.

## Conclusions

- A slow write into a provider's folder holds a coordinated write until its last byte. It is the
  documented mechanism, and the provider honored it for the whole 18 s.
- The extended attribute is undocumented, and `copyfile(3)` replaces a destination's attributes.
- Opening the path again uploads every partial version, and rests on no write landing between the
  provider's copy and its swap, which nothing promises.
