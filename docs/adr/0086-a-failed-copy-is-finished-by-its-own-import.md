# 0086. A failed copy is finished by its own import

- Status: accepted; a run the disk stopped continues its batch too, since 2026-12-24
- Date: 2026-12-12

## Context and problem

One of 698 photos failed to copy because a write timed out. The run ended, the bar said so for
under a second until the re-plan drew the photo as an ordinary new item, and the next run copied
it into a batch of its own: one import, shown as two (ARC-044, ARC-048, APP-029). A run the disk
floor stops (ADR 0027) leaves the same trace: 160 of a card's 180 files landed, and the 20 copied
once there was room again stood as a second import.

## Decision drivers

- What the user did once is one import in the sidebar.
- A photo that is not in the library is never reported, or hidden, as if it were.
- No extra reading of the card or of the files just written.
- Nothing waits on a clock (ADR 0033).

## Considered options

### One more attempt after the rest, then Try Again into the same batch (chosen)

- Good: a passing fault costs nothing and is never seen; a lasting one stays stated, with one act.
- Bad: a library volume that fails every write is asked twice for each file.
- Failure modes: a second failure ends in the incomplete state; Cancel stops either attempt.

### Retry at once, in place

- Good: no second pass.
- Bad: asks a stalled volume again while it is stalled and seven other copies press on it.
- Failure modes: the same timeout, at once.

### Retry after a delay, with backoff

- Bad: the delay is a guess. The rest of the run is already the longest wait it can offer.

### Join batches started close together

- Bad: time stands in for a fact (ADR 0033); two real imports a minute apart would merge.

## Decision

An entry whose copy fails before anything of it is in the library waits until every other entry has
settled and is tried once more, under the same admission, lease and erase rules. Failures after
publication belong to settlement and recovery and are never retried here. What still fails is
stated until the user acts; the next run into the same library from the same attachment continues
the batch, and takes whatever else the card has gained with it. So does the run after one the disk
floor stopped: the user asked for the whole card, and the disk only interrupted it. A run the user
cancelled is over, and its remainder is a new import (`ImportStopReason.leavesImportUnfinished`).

## Consequences

A batch keeps the time its first run started, however much later the rest is copied, and it can be
filled by more than one run, so a run verifies the rows it added, not the batch's
total. What lands is no longer strictly a prefix of the plan when a copy failed (ADR 0027).
A photo that landed without its sidecar is stated as incomplete, and nothing offers the sidecar
again: the photo is in the library, so the plan skips it and its companions.

## Confirmation

`ImportExecutionProgressTests` (retry, second failure, companion, continued batch),
`ImportSessionMachineTests` (which run continues a batch) and `ImportBarPresentationTests` (the
message outlives the re-plan), tagged ARC-044, ARC-048 and APP-029.

## Retirement proof

Logs of real imports (`op=mediaOperation.batch phase=secondAttempt`) showing that second attempts
never succeed would retire the second attempt; the shared batch stands on its own.

## Reversal plan

Remove the second pass in `runPlanEntries` and `batchToContinue`. No stored data changes.
