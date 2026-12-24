# 0054. Identical copies are one photo wherever the libraries and accounts are combined

- Status: accepted
- Date: 2026-11-14

## Context and problem

The test Immich server mirrors OneDrive folders that Otos also has as libraries. All
Media, Places, People, On This Day and search showed every such photo twice: on 2026-11-14,
16,670 of the 16,678 photos in the Camera Roll library had an Immich copy. Duplicates (ADR
0042) never paired them. It groups by Otos's digest, and an account's row had none, because
Otos downloads an account's original only for the user's own work (ADR 0046 §4).

The survey `docs/research/2026-11-14-one-photo-many-copies.md` found that apps which collect
from several sources show one item and keep the copies under it: Google Photos and Immich at
upload, Plex's versions, Mylio. Cleanup is a separate tool. A mirror the user keeps on purpose
is not waste. It is one photo in two places.

Decided on 2026-11-14:

- identical copies show as one photo in the views that combine libraries and accounts, whether
  the copies are in two libraries, in a library and an account, or in one folder;
- a view of one library or folder shows exactly what is on disk there, every file;
- Duplicates still lists identical copies, so they can be cleaned up — within one library or
  account unless the user asks for copies across them (2026-11-15, ADR 0042).

Decided on 2026-11-15, from the review of #756, #762 and #768 (#775):

- a library file and its own Immich mirror are never offered as duplicates;
- a Like, Dislike or named face belongs to the photo, not the copy;
- with three or more copies and the preferred library offline, only the next best reachable
  copy shows ("The next best copy only").

## Decision drivers

- A mirror the user keeps on purpose is one photo in two places, not waste; a view of one
  library or folder shows exactly what is on disk there.
- Identity by facts, never a guess: the same current SHA-1, or the server's own path
  checksum; a name and size that match are never proof.
- Reads stay index seeks: the order index cannot hold the digest, and a per-row table read
  took 17–33 s for All Media.
- No write path can leave the copies stale: SQLite triggers keep them in every write, and
  no Swift owner duplicates the rule.
- An account's original is downloaded only for the user's own work (ADR 0046 §4).

## Considered options

How the shown copy is decided:

### A stored best copy, kept by SQLite triggers in every write (chosen)

- Good: the common test reads no table row; the triggers cover every write by construction;
  mounting or unmounting a library writes nothing.
- Bad: only for a row whose shown copy's root is not in the scope does the read ask, through
  the copy key's index, whether a copy ranked before it is in the scope: a table read for
  those rows.
- Failure modes: a trigger that relied on a conflict clause of its own would abort a sync
  batch under an upsert's ABORT policy; the triggers use `copy_key_touched` and `NOT EXISTS`
  instead (v81).

### Deciding the shown copy inside each read (`NOT EXISTS` over the digest index)

- Good: nothing stored.
- Bad: the order index does not hold the digest, so every row costs a table read.
- Failure modes: 17–33 s for All Media on the reference catalog.

### Computing the hidden set once per window pass

- Good: nothing stored, and one computation per pass.
- Bad: repeated on every catalog change.
- Failure modes: 0.6–1.3 s per pass at owner scale.

### A Swift owner that recomputes the column after writes

- Good: the rule in Swift, beside the code that uses it.
- Bad: every write that moves a digest, a presence or a path would have to call it. The
  triggers cover every write by construction.
- Failure modes: a missed path leaves a photo hidden.

### Electing the shown copy in every read

- Good: nothing stored.
- Bad: the 17–33 s per-row read above. The stored best copy answers every row whose best
  copy is reachable.
- Failure modes: All Media takes tens of seconds to read.

### Storing the shown copy per scope's reachable roots

- Good: no read-time check for an unavailable library.
- Bad: every mount or unmount would rewrite every copied row of the library (16,000 on the
  reference catalog).
- Failure modes: a mount becomes a library-sized write.

What makes rows copies:

### The same current SHA-1, and one copy key per photo (chosen)

- Good: Immich speaks SHA-1, so one digest serves both; one key makes every rule of the
  photo one relation.
- Bad: migration v60 clears every digest, and every row owes its digest again, read from
  its bytes once.
- Failure modes: until a row's digest is read, its copies are not known, and a copy shows
  beside it.

### Matching by name and size

- Good: no bytes to read.
- Bad: a guess. Names repeat every 10,000 iPhone photos, and OneDrive's camera upload
  renames and converts.
- Failure modes: two different photos shown as one.

### Trusting an external library's checksum as a digest

- Good: it arrives with the listing.
- Bad: it is the SHA-1 of `path:<path>`, which no library file's bytes can match. It names
  the asset a mirrored file's path points at instead.
- Failure modes: no mirrored file ever matches.

### Downloading every external-library original to hash it

- Good: a real digest for every asset.
- Bad: about 147k downloads on the test Immich account, against ADR 0046 §4: an account's
  original is downloaded only for the user's own work.
- Failure modes: a library-sized download.

### Keeping XXH3 and adding SHA-1 beside it

- Good: no digest of every row read again.
- Bad: two digests answering one question. Immich speaks SHA-1, so one digest serves both.
- Failure modes: two digests that disagree.

### A second key beside the digest (rows are copies by digest or by pair)

- Good: a pair needs no key of its own.
- Bad: every rule of the photo — the shown copy, `has_copies`, the choice, faces, Info, the
  held choice — would ask two relations and close over both; one key makes them one
  relation.
- Failure modes: rules that close over one relation and not the other disagree.

### Writing a stand-in digest on the library file

- Good: a pair would group by the digest alone.
- Bad: the file's digest says what its bytes are, and Duplicates and enrichment read it so.
- Failure modes: a path checksum there would be a false fact.

### The asset's path checksum as a pair's copy key (v79)

- Good: the server already gives it.
- Bad: not unique across servers.
- Failure modes: two accounts with one server path for different files made them one
  photo.

How a mirrored file is paired with its asset:

### By the server's path for it, under each prefix the server lists the library under (chosen)

- Good: the path checksum makes the path exact, with no download; one request per library
  per round, with every unanswered candidate remembered, asks each path once.
- Bad: a walk reads every mirrored file again, a checksum and an index seek each.
- Failure modes: a file renamed on disk unpairs at the next walk and pairs again once the
  server lists it at its new path.

### Matching a mirror by name, size and date alone

- Good: no path to learn.
- Bad: a guess across folders. The path checksum makes the path exact, and the size and
  date only say the bytes are the same version.
- Failure modes: two different files paired.

### Pairing a mirror through the file's digest (the asset taking the file's digest, v61 to v78)

- Good: one key, the digest, for every copy.
- Bad: the pair waited for the file's bytes, read only after a cloud-only file's download,
  and the walk read only files with a digest. The path checksum already names the asset.
- Failure modes: on the reference catalog on 2026-11-17, of the 982 files the stored prefix
  named, 968 had no digest and only 14 were one photo with their asset.

### One prefix per library (v61 to v79)

- Good: one row per library.
- Bad: the test Immich server lists its library under two prefixes: 982 files under the
  stored one, and, of the other 15,955, 15,942 under a second exactly, 3 more once the path's
  normal form is matched, and 10 not on the server yet (read on 2026-11-17 from the
  catalog's path checksums and one asset's `originalPath`).
- Failure modes: with one prefix, a prefix that paired any file was kept and the second was
  never asked.

### Asking up to three candidates every owed walk

- Good: a prefix learned within one walk.
- Bad: one request per library per round, with every unanswered candidate remembered, asks
  each path once.
- Failure modes: the same three paths were asked every walk when none confirmed.

### Comparing server and library paths as bytes

- Good: no normalization rule.
- Bad: a name with an accented letter can be in either normal form on either disk.
- Failure modes: three of the reference library's files never paired.

### Normalising paths when the catalog stores them

- Good: the comparison is plain equality.
- Bad: the checksum is of the server's own bytes, which Otos does not choose, and a library
  path names a file on disk as it is; the one rule belongs where the two are compared.
- Failure modes: a stored path that no longer names the file on disk.

### Listing every asset's `originalPath` (`POST /api/search/metadata`)

- Good: every prefix known at once.
- Bad: it is about 150 requests per resync, and a second record of a path the stream's
  checksum already names. One path per prefix teaches it.
- Failure modes: a second record of the path that can disagree with the first.

### Showing a pair as one photo whatever its versions

- Good: a pair shows as one photo sooner.
- Bad: the copies' rule is identical copies; the pair waits for its versions to agree.
- Failure modes: a file edited and not yet read again by the server is not the photo the
  account holds.

When a pair is made (decided 2026-11-29):

### In the write that brings the pair's second row, the walk reconciling the rest (chosen)

- Good: a listed asset and a scanned file are never shown as two photos while their pair is
  provable: the write that lists the asset, or inserts the file, records the pair, and the
  copy triggers make the two one photo in that transaction. It reads no byte and asks the
  server nothing: a name seek and a checksum per prefix for an asset, the walk's own seek for
  a file.
- Bad: two writers make pairs, the arrival and the walk; both go through `pairSQL`'s own
  conditions, and the walk still owns unpairing, renames and the files a newly learned prefix
  explains.
- Failure modes: an asset whose prefix is not learned yet still shows beside its file until
  the probe learns it.

### Pairing only at the end-of-pass walk (until 2026-11-29)

- Good: one writer of pairs.
- Bad: the walk is a heavy load (ADR 0055) and waits its turn, while the listing it pairs
  shows at once.
- Failure modes: on the reference library on 2026-11-29, 80 new assets showed beside their
  files for 2.5 minutes. The process that listed them quit 6 s later, before its walk, and the
  next one's walk (974 ms) waited 129 s behind a memory hold, a People pass, the duplicates
  build and the derived folder.

### Hiding an account's new assets until their copies are known

- Good: no asset shows beside its file.
- Bad: for an uploaded asset the copy is known only once the file's bytes are read, which for
  a cloud-only file waits for its download; and the only quick sign of a copy, a name and size,
  is a guess.
- Failure modes: a photo that exists only on the server — a phone upload not yet in a synced
  folder — is hidden for as long as that takes.

### Running the walk before the listing is published, or ahead of other loads

- Good: the walk's pairs land sooner.
- Bad: a walk reads every mirrored file (974 ms for 11,675 files), too much for each listing
  batch's write, and ahead of the others it still waits for the machine's memory hold.
- Failure modes: a quit between the listing and the walk still leaves the pair to the next
  launch.

Which copy shows:

### A library's before an account's, then the first by root and path (chosen)

- Good: the rule reads only facts that no curation changes, so a tile never swaps under the
  pointer; a library's copy is the one Otos renders, edits and can trash.
- Bad: the copy with the user's work is not necessarily the one shown.
- Failure modes: with the best copy's library not available, only the next best reachable
  copy shows, which is another item.

### Showing the copy with the user's work (edited, liked) first

- Good: the user's work is what they see.
- Bad: curation would decide which file a tile is.
- Failure modes: liking or un-liking would swap which file the tile is, under the pointer.

Where a choice and a face live:

### On the photo: a choice written on every copy, faces read from each copy (chosen)

- Good: every read tests the shown copy's own column, unchanged; a proven deletion of one
  copy purges that row alone.
- Bad: a mirrored photo's faces are read and assigned twice.
- Failure modes: a copy the window does not hold yet, read before the write lands, shows the
  choice one pass later.

### Keeping a choice on its copy and resolving the photo's choice in each read

- Good: a choice is written once.
- Bad: every read that tests a choice — the order under a Liked filter, counts, On This Day,
  the stacks, the tile badge, Info — would need a digest lookup per row; the order index
  cannot hold the digest, so it is the per-row table read that took 17–33 s.
- Failure modes: a conflict between copies would also be decided in each read.

### Propagating faces to every copy

- Good: a face named once shows on every copy.
- Bad: faces are read from each copy's own preview, by two pipelines that draw a photo
  differently (ADR 0042); there is no face-to-face correspondence to copy along.
- Failure modes: a copy read later would need it again.

### Reading faces from one copy per photo

- Good: one reading per photo.
- Bad: the copies are not the same pixels: a library's file is read from Otos's 2560 px
  rendering, its Immich copy from a 1440 px short-edge preview drawn by libvips, which find
  different faces and boxes (ADR 0047).
- Failure modes: the face read from one copy cannot be outlined on the other's pixels, the
  copy read would change with availability, and the user's acts would have to be carried
  between readings of different pixels.

### Showing another copy's unidentified faces on the shown copy

- Good: every face any copy found is shown.
- Bad: they are the shown copy's own faces detected again from other pixels.
- Failure modes: listing both would show each unnamed face twice.

### A wall-clock time for each choice

- Good: a familiar way to order acts.
- Bad: which act came last is a fact the catalog can hold as an order.
- Failure modes: a clock can step back (ADR 0033).

Where copies are one photo:

### Only in the scopes that combine libraries and accounts; Duplicates lists them (chosen)

- Good: one library's view shows exactly what is on disk, and copies can still be cleaned
  up.
- Bad: the same file shows once in All Media and twice in its library's view when it has a
  copy there.
- Failure modes: none recorded.

### Collapsing copies in one library's or folder's view

- Good: one photo everywhere.
- Bad: that view shows exactly what is on disk (2026-11-14).
- Failure modes: a file on disk hidden from its own folder.

### Taking identical copies out of Duplicates

- Good: Duplicates shows only waste.
- Bad: Duplicates is where copies are cleaned up; only an external library's asset, which
  holds no bytes of its own, is left out (ADR 0042).
- Failure modes: copies can no longer be cleaned up.

## Decision

**A combined scope shows one copy of each set of identical copies.**
- `SidebarSelection.showsOneCopy` names these scopes: All Media, Places and its map areas,
  People and a person, On This Day, and All Imports. Search narrows these scopes, so it shows
  one copy too.
- One library's scope, an import batch's, Duplicates and its groups, and a map stack's named
  members show every file.
- The scope clause, the one choke point every scoped read shares, applies the rule. So order,
  counts, filter options, map cells and On This Day's picks agree.

**Identical means the same current SHA-1** (ADR 0018). An uploaded Immich asset's `checksum`
is the SHA-1 of its original. It arrives with its listing (`SourceListedItem.sourceDigest`)
and is the row's digest, stamped with the facts the same listing wrote. A size the server
reports later, of the same bytes, takes the place of the missing size in the stamp.
- An external library's asset (`libraryId` set) has a checksum of its path, not its bytes:
  the SHA-1 of `path:<its path on the server>` (`ImmichPathChecksum`, stored as
  `media_asset.source_path_sha1`). It is never a digest. A mirrored file's asset is one photo
  with the file by the pair below, not by a digest.
- A name and size that match are never treated as proof.

**A mirrored library file is its external asset, by the server's path for it** (2026-11-15,
because the other way, hashing each original, would download every one of them; made a fact of its own on
2026-11-17, below).
- A mirror (`immich_mirror`, schema v80) is the set of server prefixes a library's relative
  paths follow on an account's server: one server can list one library under several paths
  (an external library per mount of the same folders; on the test Immich server, two of the
  library's folders under `/srv/a/…` and the other nine under `/srv/b/…`). A prefix is learned
  from one request: `ImmichCatalogSync` takes the first library file, in path order, that no
  pair holds and that has an unpaired external asset of the same name and size not asked about
  before (`MirrorGateway.Probe.candidate`), asks the server for that asset's `originalPath`
  (`GET /api/assets/{id}`), and takes the prefix before the file's relative path. The
  modification time is no part of the candidate, as it is no part of the pair (v85, below): a
  library whose every mirror carries another time than its file learns its prefix as one whose
  times agree does. The asset's own checksum must be the checksum of that prefix plus the
  relative path. The prefix is recorded beside the others (`op=immich.mirror phase=learned
  serverPrefix=`), the walk pairs what it names, and the next round asks about the next
  unexplained file.
- **The probe is bounded by facts, not time** (ADR 0033). Each round asks one path per library
  with a candidate; a library whose candidate taught nothing asks nothing more that pass, and
  another round runs only while the prefixes the last round learned paired files. A candidate
  whose path taught nothing — the server refused to describe the asset (400/404), gave no
  path, a path that does not end with the file's relative path, a prefix that does not give the
  asset's checksum, or a prefix the library already has — is remembered
  (`immich_mirror_asked`, at the asset's path checksum then) and never asked again while that
  path stands; the probe runs only on a pass that owes the walk. Each refusal is logged with its
  reason and the folders it compared, never a file's name (`op=immich.mirror
  phase=candidateRefused reason= serverFolder= fileFolder=`, and `sharedTailComponents=` for a
  path that does not end with the file's).
- **A path matches in either Unicode normal form.** Immich hashes the path its crawl of the
  external library read from the server's own filesystem, byte for byte with no normalisation
  (`library.service.ts`, `path:${assetPath}`), so an accented name is in whatever form that
  disk holds it, and a Mac's library file can hold the same name in the other form (on the
  reference library, three files in a folder whose name has an `ä`). `ImmichPathChecksum.
  everyForm` is the one rule: the checksums of the path as given, composed and decomposed. The
  walk seeks each, the probe's confirmation accepts any, and the prefix is found by comparing
  characters, which are equal in either form. A path of ASCII alone has one form and one seek.
- **A pair** (`immich_mirror_pair`) is the fact that one library file is one external asset:
  an asset whose path checksum is the checksum of one of the mirror's prefixes plus the file's
  relative path. The sync records it from the listing alone, with no download, no digest and
  no request to the server once the prefix is known. The path checksum is the server's own
  name for the file at that path, so the proof is exact; a name and size are never it.
- **The walk** (`CatalogStore.pairMirroredCopies`) is the pair's one owner. It pages every
  file of each mirrored library, 500 per read. A paired file stands when its asset's own
  checksum is among the file's under the prefixes, with no seek; an unpaired one seeks the
  account's free asset (one no file is paired with) at each of its checksums, the prefixes in
  order. It writes only a batch whose pairs are owed: a file whose path names a free asset
  pairs, and a pair whose file's path no longer names its asset goes (a file renamed on disk
  keeps its pair through the foreign key until that walk). A walk over pairs that all stand
  opens no write. The pair goes with either row by its foreign keys.
- A library file pairs with one asset, and an asset with one file. A library two accounts
  both mirror pairs with the first account's walk; the other account's asset of the same
  file stays its own photo, and so does a second asset of the same file under another prefix.
- The walk runs first, then the probe for the files no prefix explains, then the walk again
  for each prefix learned.
- **A pair is made in the write that brings its second row** (2026-11-29). The listing write
  that lists an external asset with a path checksum pairs it with the first free file of a
  library the account mirrors whose name sorts as the asset's (in either Unicode normal form)
  and whose path under one of the library's prefixes has that checksum
  (`MirrorGateway.pairListedAsset`). The scan or reconcile write that inserts a library file
  pairs it with the free asset its path names under an account's prefixes
  (`MirrorGateway.pairArrivedFile`, the walk's own seek). The name only chooses which files to
  test; the checksum is the proof. Each announces `.copies` like the walk, and is counted in
  the write's own log line (`mirrorPaired=` on `op=catalog.source.changes` and
  `op=catalog.scan.batch`; `op=immich.mirror phase=pairedOnArrival writer=reconcile` for a file
  one filesystem event brought). The walk stays the pairs' reconciler: it unpairs what no longer
  stands, pairs what a newly learned prefix explains, and finds standing what an arrival
  paired.
- The walk is owed only when what it reads moved since the last walk that did not fail (ADR
  0032 rule 8): the pass's own listing applied a change, or a library's paths, sizes or dates
  changed (`CatalogStore.libraryNamespaceRevision`, moved by every namespace revision of a
  library and by a library coming or going). A pass with neither reads no mirror and asks the
  server nothing (`op=immich.mirror phase=held`): on an idle session of the reference library the walk had
  read 56 pages (1,574 ms) and asked the server three paths every five-minute poll with
  nothing listed. A server or Store failure leaves the walk owed; the server refusing to
  describe an asset (400/404) is an answer and does not.

**A pair is one photo unless its bytes are proven different** (decided 2026-11-29, v85;
superseding the version check decided 2026-11-17). The path says the two rows are the same
file, the account's asset the server's mirror of the library's file.
- Both rows have a current digest and the digests differ: the two hold different bytes at one
  path — the file edited on one side and not yet copied to the other — and are two photos,
  each shown where it is, until a read makes them agree. The pair itself stays: it is a fact
  about paths, and the next read of the same file's new bytes needs no new walk.
- Otherwise the pair is one photo, shown from the library (the shown-copy rule below). Until
  v85 it also had to pass rsync's quick check, the asset listed with the file's current size
  and whole-second modification time (with the time alone while the server reports no size,
  v83). That check split files nobody changed: two copies of one cloud file carry the
  modification times their own clients wrote, and on a reference library 3 of 11,643 pairs
  disagreed by hours (one by 14,100 s, at one size) while holding the same SHA-1 once the
  mirror was read. Each showed twice in All Media, the account's tile blank while its server's
  thumbnail queue (3,087 waiting) had not reached it; the user saw a blank tile of a photo
  their library showed, and only opening it, which downloaded the mirror and read its digest,
  made it one photo. A library file edited where the server has not read it yet is also one
  photo now, shown from the library, which is the version on this Mac.

**The copies of a photo share a key, and SQLite keeps it** (schema v79, v80).
- `media_asset.copy_key` is a row's current digest of some bytes in a library or an account;
  for a pair that is one photo, both rows take one key: the digest either holds, else the
  pair's own key, `pair:<account root id>:<asset path>` as bytes — the pair table's unique key,
  which never equals a 20-byte digest. A path checksum is not that key: two accounts on two
  servers with one server path for two different files would give four rows one key, and one
  photo would be hidden as the other's copy. Every rule of the photo below — the shown copy, `has_copies`, the
  photo's choice, its faces, Info's `Copies` row and the window's held choice — groups by the
  key (`PhotoCopySQL`, `idx_media_asset_copy_key`), so a digest group and a mirror pair are
  one relation, not two.
- The copy triggers set the key in the write that moves what it reads: a row's digest, its
  stamps, its size or mtime, its presence, its path, or its pair's other row's. The pair
  table's triggers do the same when a pair comes or goes. The key is a projection of facts the
  catalog holds and the triggers rebuild in every write; nothing writes it by hand.
- No trigger relies on a conflict clause of its own. SQLite runs a trigger's statements under
  the policy of the statement that fired it whenever that statement has one, and an upsert's
  `DO UPDATE` has ABORT: the scan's and the sync's upserts fire these triggers. So the keys a
  program regroups are held in `copy_key_touched`, a table with no key, where a key put twice
  is no conflict, and a person's photo is added only where `NOT EXISTS` finds none (v81).

**The shown copy is a library's before an account's, then the first by root and path,
among the scope's reachable roots.**
- A library's copy is the one Otos renders itself, can edit in full resolution without a
  download, and can move to the Trash.
- The rule reads only facts that no curation changes. So liking, editing or un-liking a copy
  never swaps the tile under the pointer.
- With three or more copies and the best one's library not available, only the next best
  reachable copy shows. When the library is back, its copy shows again.
  Identity is the path, so that is another item: the grid's no-blank rule holds for each
  path, and the returning copy's tile paints its own thumbnail as any newly shown item does.

**Which copy is best is stored, and SQLite keeps it.**
- `media_asset.shown_copy_root_id` is the root of the best present copy ranked before a row,
  in any root, NULL for the best copy itself. It counts only present copies in a library or an
  account.
- `media_asset.has_copies` (v64) is 1 when another present row shares the row's copy key.
- The copy triggers recompute both for the key a write leaves and the one it joins: on an
  insert, a delete, an update of the digest, its stamps, the file's size or mtime, its presence
  or its path, and a pair coming or going. They run in the transaction of every write, so no
  write path can leave them stale and no Swift owner duplicates the rule.
- A scope hides a row when its shown copy's root is in the scope. Only for a row whose shown
  copy's root is not in the scope (its library not available) does the read ask, through the
  copy key's index, whether a copy ranked before it is in the scope. That is a table read for those
  rows alone, so mounting or unmounting a library writes nothing. A scope that holds every
  library and account root (`holdsEveryCopyRoot`, from the root registry) has every best copy
  in reach and does not ask: its read is the one it was before.
- The window's date indexes, the stack candidates' and On This Day's carry both columns (v60,
  v64), so the common test reads no table row.

**A choice and a face belong to the photo, not the copy** (2026-11-15).
The copies are the same relation the shown copy uses: the same copy key, which a digest group
and a mirror pair that is one photo both give.
- **A choice is written on every copy.** A Like, Dislike or un-choice on any copy is written on
  all its copies, whatever their presence, in the same transaction (trigger
  `media_asset_choice_made`). So the order, the counts, the Liked filter, On This Day's
  ranking and exclusion, the stacks, the tile badge and Info all read the shown copy's own
  column, unchanged, and agree.
- **The latest act wins when copies meet.** `media_choice_sequence` orders every choice act in
  the catalog (`choice_sequence`), an act order rather than a clock. When a copy joins a photo —
  its digest is read, its mirror pairs, its listing names it — every copy takes the choice of
  the latest act among them. Choices made before v64 have no act: they rank before every act,
  Liked before Disliked before Not Rated, and v64 gave each photo one choice by that rule.
- **The files of a photo share it too.** A choice is written on every file of the photo a copy
  is a file of (ADR 0092); that write names every copy itself, so the trigger stays out of it.
- **Undo** writes the previous choice back on the copy it named, which is an act, so every copy
  takes it.
- **Overlay keeps one lifecycle.** Each copy holds the photo's choice in its own row, so a
  proven deletion of one copy purges that row alone and the photo's choice lives on the others.
- **A face on any copy is the photo's.** Faces are read from each copy's own preview and stay
  on the copy (`PhotoFaceSQL`). A person's photos, People and the People filter test a row's
  own faces and, only for a row with `has_copies`, its present copies' faces through the copy
  key's index. A person's narrow scope seeks its faces' photos and their copies. A person's photo
  count counts each photo once (`PeopleSnapshot.photos`).
- **Every copy shows the photo's people.** Info's People section and the photo menus list the
  shown file's own faces, then each visible person named only on another present copy, with
  that copy's face; its box is of that copy's pixels, so it is outlined only where that copy
  shows, and an act on it acts on that copy (ADR 0047, `CatalogPeopleState.faces(of:)`).
  The Person sheet's row shows each photo once, a likeness never compares a photo with its own
  copy, and the unchecked tally counts a photo once (ADR 0047).
- Edits stay on the copy they were made on.
- **Within one library**, two files with the same digest are one photo in the combined scopes:
  All Media shows one tile, the first by path. The library's own view shows both files, and
  Duplicates lists them as one identical group to clean up, within their library (ADR 0042).
  A Like or Dislike on either is written on both, and each shows the other's named faces.
  Duplicates' keeper rule therefore never meets two identical copies with different choices.

**The window shows a held choice on every copy it holds** (APP-086). Each tile's detail carries
the digest its copies share (`MediaTileDetail.copyDigest`, the trigger's own `isCopy` test), and
a choice is held in `MediaChoiceOverlay` for the act's targets, the other files of their photos
the grid's stacks hold (ADR 0092) and every tile the tile store
holds with the same digest, under the act's one command: they show it in the step that applies
the act, a read retires it on each as on the target, and a failed write withdraws it from each.
A copy the window does not hold yet is read from the catalog when it comes into view; read
before the write lands, it shows the choice one pass later.

**Info names where the other copies are.** The File section's `Copies` row lists the library
or account of each other present copy, in the order copies are shown in. It reads `None` when
there is none, and `Not Checked Yet` while the item's digest is owed, so a copy not found yet
is never reported as none.

## Consequences

- Migration v60 clears every digest. Every library row owes its digest again, read from its
  bytes once, downloading an evicted cloud file under the free-space floor (ENR-008). Every
  Immich account owes a full resync, which lists each asset with its checksum.
- Until a row's digest is read, its copies are not known, and a copy shows beside it.
- Migration v61 adds `source_path_sha1` and `immich_mirror` and owes every Immich account a
  full resync, so each external asset is listed with its path checksum. A library's mirror is
  learned from the server once, with one asset request, and pairing a whole library is a
  pass's batched writes. A mirror goes with either root.
- Migration v79 adds `immich_mirror_pair`, `copy_key` and its index, and the copy triggers
  over the key; clears the digests v61's pairing wrote on external assets; and gives
  `person_photo` the key in place of the digest. Pairs are recorded at the account's next walk,
  which every launch owes. Its cost on a generated reference-shaped catalog is in
  `docs/research/2026-11-17-mirror-pairs-by-path.md`.
- A walk reads every mirrored file again, a checksum and an index seek each, and writes only
  the pairs that are owed, so a walk over pairs that all stand opens no write transaction
  (`BackgroundOwnersIdleTests`). `CatalogStoreQueryPlanTests.mirrorReadsSeekTheirIndexes`
  holds its reads to index seeks.
- Only a row a write inserts, moves or relists with new facts can bring a pair's second row.
  The write reads the mirrors once, for the first such row; for each such asset of a mirroring
  account it seeks the pair table and the library's name index, and for each such file the
  walk's checksum seek per prefix. An unchanged row reads nothing more, so a resync of unchanged
  assets runs the statements it ran before (`CatalogSQLTextTests`).
- A file renamed on disk unpairs at the next walk and pairs again once the server lists it at
  its new path; one renamed on the server first pairs once the rename reaches the catalog: the
  listing or the library's namespace that moves owes the walk (`ImmichMirrorHoldTests`).
- Migration v80 rebuilds `immich_mirror` with the prefix in its key (its one row per library
  becomes the first of the set), adds `immich_mirror_asked`, makes the copy triggers that spell
  the key again, and rekeys every pair's rows. On the reference library the account's next owed
  walk — the first pass of every launch — asks the server one path, learns the second prefix
  and pairs about 15,945 more files, so All Media shows about that many fewer items; a further
  request is made only if a file no prefix explains still has a candidate asset, and that one
  is remembered. Its cost on a generated reference-shaped catalog is in
  `docs/research/2026-11-17-mirror-pairs-by-path.md`.
- Migration v81 makes `copy_key_touched` again with no key and the face triggers again with
  `NOT EXISTS` in place of `OR IGNORE`. Before it, an Immich asset listed before the server read
  its size, paired, and listed again with its size aborted its batch in the copy trigger; the
  batch was never acknowledged, so every later pass failed on it and the pair stayed two photos
  (the reference catalog, 2026-11-19: 151 assets). It rewrites one empty table and two triggers.
- Duplicates never lists a file and its mirror (ADR 0042, 2026-11-15): an external
  library's asset is never a copy there, so nothing can keep it and send the only bytes to the
  Trash.
- Migration v64 adds `has_copies`, `media_choice_sequence` and `choice_sequence`, rebuilds the
  digest index and the six indexes that carry the tested columns, recomputes every row with a
  digest, and gives each photo whose copies disagree one choice. Its cost on a generated
  reference-shaped catalog is in `docs/research/2026-11-15-photo-level-copies.md`.
- Faces are read from every copy, so a mirrored photo's faces are read and assigned twice: on
  the reference shape, 16,000 more preview readings than photos, once each (the readings are
  stamped and never repeat). The photo counts once in every count People shows.
- A digest write recomputes its group in the same transaction, about 0.7 ms on the reference
  catalog. It notifies `.copies`, which the combined scopes, People and Duplicates are built
  from, only when it changed which files are copies: where the written row stood before and
  after the write (`DigestStanding`, read in the same transaction) says whether it joined or
  left a copy key another row holds, or its pair's asset took its digest as their key. A digest no other
  copy holds — most of a library's backlog — notifies only `.detail` (the tile's copy digest,
  Info's `Copies` row), and a digest written again unchanged notifies nothing. On the reference
  library a read-only session that imported and edited nothing announced `.copies` for 226 of
  its 277 changes, one per digest read, and each woke All Media's order, People and Duplicates
  (2026-11-16 scorecard). It notifies `.choices` too when a copy that joined a photo took its
  choice (`choice_sequence.joins`).

## Confirmation

- APP-081 (one copy in the combined scopes) is validated by `OtosTests/OneCopyTests.swift`,
  `OtosTests/ImmichMirrorTests.swift`, `OtosTests/ImmichMirrorPrefixesTests.swift`,
  `OtosTests/ImmichMirrorHoldTests.swift`, `OtosTests/ProjectionEnrichmentCoalescingTests.swift`,
  `OtosTests/CatalogStoreQueryPlanTests.swift` and
  `OtosTests/CatalogStoreSchemaMigrationTests.swift`.
- APP-082 by `OtosTests/OneCopyTests.swift`; APP-089 (a choice and a face belong to the
  photo) by `OtosTests/PhotoCopiesTests.swift`, `OtosTests/OneCopyTests.swift`,
  `OtosTests/ImmichMirrorTests.swift` and the query-plan and migration suites.
- `CatalogStoreQueryPlanTests.mirrorReadsSeekTheirIndexes` holds the mirror's reads to index
  seeks, and `BackgroundOwnersIdleTests` holds that a walk over standing pairs opens no
  write transaction.
- Review rule: no Swift owner writes `copy_key`, `shown_copy_root_id` or `has_copies`; the
  triggers are their one writer.

## Retirement proof

Retired only by a superseding ADR that shows copies can be known another way at the same
cost (for example Immich reporting a library file's content digest for an external asset), or
a product change that shows every copy in the combined scopes.

## Reversal plan

Drop the scope clause's one-copy rule and `SidebarSelection.showsOneCopy`, so every scope
shows every file; drop the copy triggers, `copy_key`, `shown_copy_root_id`, `has_copies`,
`immich_mirror`, `immich_mirror_pair`, `immich_mirror_asked` and the choice sequence in a
schema migration, and give `person_photo` its own key again. Choices already written on every
copy stay on each. Retire APP-081, APP-082 and APP-089. The SHA-1 digest (ADR 0018) stays for
Duplicates.
