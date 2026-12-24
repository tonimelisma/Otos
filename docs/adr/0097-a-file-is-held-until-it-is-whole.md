# 0097. A file written into a library is held until it is whole

- Status: accepted
- Date: 2026-12-24

## Context and problem

An import copies into the library folder itself, under a hidden name, and a card's video can take
a minute. In a OneDrive folder the provider uploaded the half-written file after about five
seconds and put a new file in its place; the copy was left writing to an evicted one, where every
write times out for good
([research](../research/2026-12-24-writing-into-a-cloud-folder.md)). ADR 0086's second attempt met
the same end (ARC-048, ARC-049).

## Decision drivers

- Files are written straight into the library, on its own volume.
- A slow card, a large video and any provider are ordinary.
- Nothing waits on a clock, and nothing rests on undocumented behavior.

## Considered options

### Hold a coordinated write for the whole copy (chosen)

- Good: documented; the provider waits; the file is uploaded once, whole.
- Bad: one call to the file coordination service for each file.
- Failure modes: a refused hold fails the copy, logged with the coordinator's own error.

### Write the file outside the provider's folder and move it in

- Good: no provider ever sees a partial file.
- Bad: the maintainer wants the library written directly.

### Repeat the timed-out write

- Bad: measured never to succeed; the descriptor's file is no longer the library's.

### Open the path again and go on

- Bad: uploads every partial version, and a byte written between the provider's copy and its swap
  could be lost.

### Mark the file to be ignored until published

- Bad: an undocumented attribute, which `copyfile(3)` replaces while it copies.

## Decision

`CoordinatedWrite` holds every file an import writes into the library, from before its first byte
until its last: inside `CopyfileTransfer.copy`, and around a camera's download, whose bytes
ImageCaptureCore writes. Exports and RAW conversions are written in the system's replacement
directory and moved in whole, so they need none.

## Consequences

A slow writer into a library must hold its file. The hold is not reentrant: nothing inside it may
coordinate the same file. An asynchronous hold keeps one thread of its own queue while it lasts.
ADR 0086's second attempt stays, for the faults that do pass.

## Confirmation

`CopyfileTransferTests.theDestinationIsHeldForTheWholeCopy` (ARC-048) and
`anAsynchronousWriteIsHeldUntilItEnds` (ARC-049). A failed copy's log names the file it was writing
and the file at its path (`writtenFile`, `fileAtPath`), so a swap shows.

## Retirement proof

A provider's folder in which a file written over minutes is left alone without a hold.

## Reversal plan

Call `copyHeld` and `session.download` directly and remove `CoordinatedWrite`. No stored data
changes.
