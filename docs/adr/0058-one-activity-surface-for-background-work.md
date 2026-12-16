# 0058. Background work is shown in one Activity surface, read from the owners' own status

- Status: accepted
- Date: 2026-11-21

## Context and problem

Most of Otos's work runs unasked: enrichment reads every photo (thumbnails, previews,
details, digests), the materializer downloads cloud originals, faces are found and put
together into people, places named, search prepared, photos described, duplicates
grouped, details re-read after a parser fix, and each Immich account synced. On the reference
cloud library some of it lasts hours. Before this ADR none of it was visible except People's
unchecked tally (DES-109), search's still-reading count inside an empty result (DES-108) and
an account's status in Settings. A user needs to see what is going on,
and when, unintrusively; a sidebar line plus scope lines was chosen from six options
(2026-11-21: a footer at the grid's end, a Window ▸ Activity panel, a toolbar indicator, and a
per-photo Info section were the others).

Every background owner already keeps its bookkeeping in one `OwnerActivity` and reports an
`OwnerStatus` (ADR 0032 rule 8): requests owed, passes running, work held, a backlog walk,
and the machine hold its next unit waits on (ADR 0057). Nothing published it; the logs and a
tour's session end read it.

### MECE Decision Scope

This ADR owns how the window learns what background work runs, which work is named and how,
and where it is shown. It defers each owner's work and its holds to its own ADR (0009, 0027,
0046, 0047, 0048, 0051, 0053, 0057), quiescence to ADR 0032, and the surface's look to
`docs/design/activity.md` (DES-124, DES-125).

## Decision drivers

- The user sees what is going on, unintrusively: is it done, working, or stuck.
- One owner per fact: the board holds no copy of an owner's state; it reads each owner's own
  `OwnerStatus`.
- Every number is a count Otos holds: no percentage, remaining time or rate.
- Time never stands in for a fact (ADR 0033): no poll, no minimum time on screen.
- A problem is said only when the user would notice it, named for what Otos does.

## Considered options

How the window learns what runs:

### `ActivityBoard` reads every owner's status on each ring of its doorbell (chosen)

- Good: reading the status on every ring is as current as the last ring; a round that
  changes nothing publishes nothing.
- Bad: the board's loop reads up to a dozen owners per round, each owner's troubles
  included.
- Failure modes: an owner that adds a backoff without its cause in `troubles()` reads up to
  date while it waits.

### Owners push a state to the board

- Good: no reads per round.
- Bad: the materializer begins and ends a pass in one synchronous step, and enrichment's
  held work is known only to it. Reading the status on every ring is as current as the last
  ring.
- Failure modes: a pushed partial state goes stale whenever a step changes the owner's state
  without a push.

### The view model polls `ownerStatuses()`

- Good: no doorbell to wire.
- Bad: a poll stands in for facts the owners can report (ADR 0033).
- Failure modes: the status is as old as the last poll.

Where it is shown:

### A sidebar line with its popover, plus each scope's own line (chosen)

- Good: one place to look, out of the toolbar (DES-040), and a scope says in its own bar
  when its result is still being built.
- Bad: the line is only as visible as the sidebar's foot.
- Failure modes: none recorded.

### A toolbar indicator

- Good: always in view.
- Bad: DES-040 keeps operation status out of the toolbar.
- Failure modes: something is enriching nearly always, so it would be a permanently busy
  control in the chrome.

What a row says:

### Status, not history: needs you, working, paused, waiting or up to date (chosen)

- Good: answers "is it done, working, or stuck"; a waiting row keeps waiting, with what
  stopped it still said, until its count says an item finished.
- Bad: no time is shown.
- Failure modes: a short pass with nothing else running shows on the line for as long as it
  runs.

### Start and finish times per kind

- Good: a record of when each kind last ran.
- Bad: shipped first and rejected: a list of when things finished does not say whether
  anything is still owed, and the user asks "is it done, working, or stuck", not "when".
- Failure modes: a status window read as a record of when something was done.

### A bare `Waiting to try again`

- Good: short.
- Bad: shipped first and rejected as unreadable: it names neither the problem nor what
  happens next, which the HIG asks of a stalled process (Progress indicators).
- Failure modes: it was inferred from a backoff wake that cannot say why it was armed.

### Every cause said, each item's failure with its count

- Good: every failure visible.
- Bad: shipped first and rejected by the owner (2026-11-27): `The server didn’t answer for
  114 items` and `The server sends 934 items only when you open them` named neither a source
  nor anything the user could do, about items they could not see missing.
- Failure modes: the second blamed the server for Otos's own rule.

### A kind works while any owner of it is busy

- Good: simple.
- Bad: shipped first; a retry of a parked item is busy and moves nothing (decision 2).
- Failure modes: the row flipped between a bar with a spinner and a pause at every retry.

### Holding a waiting row on screen for a while after a retry

- Good: a steadier row.
- Bad: time standing in for a fact (ADR 0033); the row waits until its count says an item
  finished.
- Failure modes: a row that says waiting after the work moved, or working after it stopped.

### Holding a short job on screen for a minimum time

- Good: a short job is seen.
- Bad: time standing in for a fact (ADR 0033); the line names the work that has run longest
  instead, so a short job beside a long one changes only the count.
- Failure modes: a line that shows work that is not running.

Which rows are listed:

### One row per kind, only those that run, wait or need the user (chosen)

- Good: people expect a task to succeed and need to hear only when it does not; a problem
  names its source.
- Bad: kinds that are up to date are one line, `Everything else is up to date`.
- Failure modes: none recorded.

### Every kind listed, `Up to date` included

- Good: every kind always in view.
- Bad: shipped first; replaced by decision 6.
- Failure modes: nine `Up to date` rows hid the two that mattered.

### A row per source

- Good: each library and account seen on its own.
- Bad: the popover answers "what is Otos doing"; one row per kind of work, with a problem
  naming its source, says it without repeating every kind under every library and account.
- Failure modes: every kind repeated under every source.

How far a row has come:

### The stretch's own tally: finished since it began, and an exact count of what is left (chosen)

- Good: needs only the walk's count; says how much of what is under way is done.
- Bad: each count is one COUNT over a partial index, which reads every owed row: on a
  backlog of 160,000 items, counted whenever its owner's work moved, the counts read 4 GB of
  the disk in one tour and raised a click's return from 239 to 402 ms (2026-12-06). It is read
  once a round per owner, whatever kinds it serves, and a working owner's again only once nine
  times what the last round's counts took has passed.
- Failure modes: a failed count publishes nothing new (ADR 0032 rule 4); a bar that lags its
  owner's writes by up to nine counts' time.

### Only the counts Otos already held (People's tally, the items a trouble stops)

- Good: no new counts.
- Bad: shipped first and rejected; the counts that say how far work has come are cheap:
  each count is one COUNT over a partial index that already exists, read only when its
  owner's work moved.
- Failure modes: a spinner beside `Reading photos` said neither what the work was nor how
  far it had come.

### A total of the whole library per kind

- Good: a library-wide figure.
- Bad: its eligible set is a second predicate per kind that would have to agree with the
  walk's exactly; the stretch's own tally needs only the walk's count, and says what the user
  asks: how much of what is under way is done.
- Failure modes: two predicates that disagree.

### Rows written as `done`

- Good: counted at the write.
- Bad: units differ across owners (a pass writes several rows for one item).
- Failure modes: a written count is not an item count.

## Decision

1. **One owner answers "what is Otos doing": `ActivityBoard`**, an actor per window. It holds
   no copy of any owner's state. Each watched owner's `OwnerActivity` rings the board's
   doorbell (`ring`) in the steps that can change whether it works or is held — a request, a
   pass beginning or ending, a settle, a hold set or cleared — and the background room's
   observation rings it on every change of conditions, from which a description's hold is
   read (`heldNow`). One loop, woken by the doorbell (`.bufferingNewest(1)`), reads every
   watched owner's `OwnerStatus` as a value and applies the round in one synchronous step
   (ADR 0032 rules 1, 3). A round that changes what the board shows publishes one
   `ActivitySnapshot`, newest wins, and logs `op=activity phase=changed`.
2. **Status, not history: needs you, working, paused, waiting or up to date.** A kind works
   while an owner serving it moves its work: not quiescent, with items left that are not
   parked (`WorkProgress.counted`'s `parked`, the items that wait out a failure or are being
   tried again). Busy alone is not enough: an owner retrying parked items is busy, and a retry
   that fails moves nothing — read as work, a library with a thousand paced rows flipped its
   row between working and waiting at every retry, its progress bar disappearing and
   reappearing all the time. A kind is paused while every owner moving it
   waits on a hold. A kind that cannot move waits while something stops it or items it has
   left are parked, and keeps waiting, with what stopped it still said, through its owners'
   retries until it has finished an item more than when it began to wait — a fact its count
   reports, never a time (ADR 0033) — or nothing of it works or waits. An owner that is only
   a kind's detail (the downloads behind the photos to show, `Watched.Role.detail`) never makes
   it work. An owner that groups a kind's finished items (`Watched.Role.grouping`: People's
   assignment, the duplicate groups) has no count; while only it moves the kind, the row says
   that it groups (`Grouping faces into people`, `Grouping duplicates`), draws a spinner in
   place of a bar, and keeps its count only while items are left. The board keeps when a kind's stretch of work began, which only orders the line;
   no time is shown. A list of finish times was rejected (2026-11-21): it is a status
   window, not a record of when something was done. An Immich account is listed only while it
   is offline (waiting) or signed out (needs you). Its connecting, its sync's counts and the
   assets its server had not processed were a row too, and were taken out (2026-12-16): the
   user reads nothing in them they can use, since the account brings itself up to date, and a
   handful of assets a server never processes kept the row there for good.
3. **A problem is said only when the user would notice it** (what the user cares about;
   `docs/research/2026-11-27-activity-and-the-hig.md`). Every round asks each watched owner
   what stops its work (`QuiescentOwner.troubles()`, `OwnerTrouble`), and the cause carries
   its standing (`OwnerTrouble.Standing`):
   - **needs you**: something the user can fix and nothing moves until they do — a full disk,
     Apple Intelligence turned off, a signed-out account (with `Open Settings…`). Said first,
     on the line too, whatever else works.
   - **unavailable**: a source or service the work needs — a cloud provider named as the
     sidebar names its library (`OwnerTrouble.sources`), the face model, Apple Intelligence
     not ready, not responding or busy, place names or search failing. Said on the row it
     stops.
   - **retried**: one item failed — a download, a ranged read a server did not answer, a RAW's
     camera support, faces, a description — and is tried again on its own. Never said: the
     user notices nothing, and people need to hear only when something does not succeed
     (HIG Feedback). The item stays in its kind's count, parked, and a row whose items all
     wait says only `Otos will try these again later.` A server that stops answering for a
     whole account is said on the account's row.
   - **user work only**: an item whose source sends its original only for the user's work
     (ADR 0046 §4). No background work can do it, so it is no work left at all: neither said
     nor counted. It read `The server sends 934 items only when you open them. Otos will try
     again.` — a cause that blamed the server for Otos's own rule, and a promise no retry
     could keep.

   Every owner that arms a backoff wake reports the failure it waits out; a wake alone is
   never read as a trouble, because a wake says when, not why. Enrichment's pacing ledger
   records the cause of each row it paces (`RetryLedgerEntry.cause`) and the outcome it was
   claimed for, and keeps the row until its read lands, so its entries are the rows
   held back now. Every cause is logged at a session's end (`op=owners.trouble`) and on each
   board change, said or not.
4. **Outcomes the user would notice missing, named for what Otos does.** `ActivityKind` names
   outcomes (DES-035), each said as a verb and the thing Otos makes, so the user knows what it
   does and where to find what it gives them (HIG Writing: "Choose words that are easily
   understood and convey the right thing"; Progress indicators: "Avoid vague terms"):
   - `Making thumbnails`: thumbnails and previews made or remade, with the background
     downloads it waits on as its line. Never an Immich account's thumbnails: the account's
     sync brings them.
   - `Reading photo info`: the details the Info pane shows — dates, camera, lens, place — read
     from each file or an account's server, and read again by a metadata refresh.
   - `Scanning for faces`: faces detected in stills' previews and videos' frames, then grouped
     into people. Most of the work is detection, which "finding people" overclaimed; Apple's
     Photos counts the same work as photos "scanned".
   - `Looking up place names`, counted in the map's areas (`locations`), never in photos.
   - `Indexing for search`: what search compares a query with, made for each item — no label
     is identified, which "detecting" would claim.
   - `Writing descriptions`.
   - `Finding duplicates`: the groups, the render signatures they compare and the digests that
     tell exact copies apart.

   Enrichment is one walk serving four of these; each owed row is filed under exactly one
   (`EnrichmentPurpose`: a thumbnail, a video's faces, the photo info, the digest, the first
   that applies), alike in Swift at the claim and in SQL in the count
   (`EnrichmentClaimGateway.purposeSQL`). Names that hid the work were rejected —
   `Showing photos`, `Finding people`, `Reading details` for three unrelated jobs (2026-11-27;
   `Reading details` is obscure) — and `Making thumbnails` while it counted an
   account's details as thumbnails still to make ("it doesn't make any sense"). Downloads are a
   means, not an outcome, so they are no row. `BackgroundOwnerSet.activityOwners()` is the one
   map from owner to kind; one owner can serve several kinds, each counted and stopped apart
   (`QuiescentOwner.progress(for:)`, `troubles(for:)`), and several owners can count one kind
   (a still's faces and a video's), which the board sums. The projection's publications, the
   People gallery's tally and the derived folder's launch tidy are machinery and are not
   watched. Work that has its own surface — an import, Move to Trash, export, reorganization, a
   pane's download — is not listed (one fact, one owner).
5. **Every row says how much is left, exactly**, with a progress bar (2026-11-26). Each kind has one owner
   that counts its work, or several whose counts it sums (`QuiescentOwner.progress(for:)`,
   `WorkProgress.counted`): the items each has finished, counted at each write the catalog
   accepted (`OwnerActivity.finished`; enrichment counts the rows of a fully applied batch by
   the outcome each was claimed for), what is left, an exact COUNT over the very predicate its
   walk reads, through the same partial index — enrichment's claims per root, by outcome; the
   stills not yet checked for faces, less those whose server has no image of them; unnamed place cells; owed search embeddings; owed
   descriptions; owed render signatures — and how many of those are parked. The board asks again only when that owner's work has moved (`OwnerWork`),
   so a round woken by anything else reads no count. A count reads every item left, so its
   cost grows with the backlog, and the board bounds it by what it measures: it asks each
   owner once a round, for all the kinds it serves (enrichment's one count answers four), and
   asks working owners again only once nine times what the last round's counts took together
   has passed since they ended — counting then takes at most a tenth of the time, whatever the
   backlog and however many owners count (paced per owner, seven owners' counts still read
   the catalog 11,014 times in one tour). The count is a measurement, not a fact time stands in for (ADR
   0033): no row waits on it, and the board asks at once for an owner's first count and for
   an owner that settled, so a row that stops working or starts waiting says so with its
   count; a kind that starts or finishes while its owner works on another says so at that
   owner's next count. Each owner's last count stands when a stretch ends: dropping it made
   every round's count due at once while any kind of the owner was up to date, and the
   first paced build read enrichment's backlog 299 times in one idle minute. Each count logs `op=activity.count` with its owner, kinds and duration. A stretch of work keeps its start: `done`
   is what the owner finished since then and `total` is that plus what is left, which the bar
   draws; the row says what is left (`39,902 photos and videos left`), the number a user reads
   at a glance, where `19,659 of 20,715` named a total from when the stretch began that matched
   nothing they knew. A fall of the count is not work done: an item stops being owed when its
   facts change again or its row goes, and a writer whose every attempt failed had read as
   thousands done; whatever the problem, the status is right (2026-11-26). A
   row draws its determinate bar only while it works; a paused or waiting row keeps its count
   and draws none: there is no progress to show. A row draws one indicator:
   its bar while it works, a spinner only while it works with nothing counted, a warning while
   it needs the user, none while it waits (HIG Progress indicators: never switch between a
   spinner and a bar). A failed count publishes nothing new (ADR 0032 rule 4). No row shows a
   percentage, a remaining time or a rate: every number is a count Otos holds.
6. **Only what runs or waits is listed.** The popover lists the kinds and accounts that work,
   are paused, wait or need the user, and says `Everything else is up to date` for the rest
   (2026-11-21: only running or stuck). Apple's Feedback guidance is that people expect
   a task to succeed and need to hear only when it does not; nine `Up to date` rows hid the two
   that mattered.
7. **One place to look, plus the scope's own line.** The sidebar's foot carries the Activity
   line and its popover, which is read-only but for a row's one act (DES-124; DES-040 names it). A scope whose result is still
   being built says so in its own bar (DES-125): People and search already did, and the
   duplicates bar says `Still looking for duplicates` while the groups are built and nothing
   would move.

## Consequences

- A short pass with nothing else running shows on the line for as long as it runs. That is
  the fact, and the line's spinner and words change with it.
- An owner that adds a backoff must add its cause to `troubles()`, or its row reads up to
  date while it waits, and count the items it holds back as parked, or its row reads working
  while it retries; `OwnerTrouble.Cause` is the vocabulary, a new cause needs its standing,
  and one the user is told needs its sentence in `ActivityPresentation.troubleText`.
- A failure that is never said is still in the logs: `op=owners.trouble`, the board's
  `op=activity phase=changed`, and a diagnostics export.
- The board's loop reads up to a dozen owners per round, each owner's troubles included. Rings coalesce to one round at a
  time, and a round that changes nothing publishes nothing.
- A new background owner is shown only when `BackgroundOwnerSet.activityOwners()` names its
  kind.

## Confirmation

- APP-096 (the Activity surface) is validated by `OtosTests/ActivityBoardTests.swift`,
  `OtosTests/ActivityProgressCountTests.swift`, `OtosTests/EnrichmentScheduleTests.swift`,
  `OtosTests/ImmichCatalogSyncTests.swift` and `OtosTests/PhotoDescriptionTests.swift`.
- DES-124 and DES-125 in `docs/design/design-system.md`, with `docs/design/activity.md`, hold
  the look.
- Review rule: a new background owner's kind is named in
  `BackgroundOwnerSet.activityOwners()`, a new backoff adds its cause to `troubles()`, and a
  cause the user is told has its sentence in `ActivityPresentation.troubleText`.

## Retirement proof

Retired only by a superseding ADR that shows the user no longer needs to see background
work (for example none of it lasts long enough to notice), or a platform surface for an app's
background work that replaces the sidebar line.

## Reversal plan

Drop `ActivityBoard`, `ActivitySnapshot`, the sidebar's Activity line and popover and the
scopes' still-building lines; owners keep their `OwnerStatus`, which the logs and a tour's
session end read. Retire APP-096, DES-124 and DES-125. Nothing is stored.
