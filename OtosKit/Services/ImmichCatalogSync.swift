import Foundation
import ImageIO
import OSLog
import Synchronization
import UniformTypeIdentifiers

/// An account's sync stream as the catalog sync sees it. `ImmichSessionSyncSource` is
/// the server; a test scripts one.
nonisolated protocol ImmichSyncSource: Sendable {
    /// One pass of the stream: from the session's cursor, or, `fromZero`, from a cursor the
    /// server discards first, so it lists everything the account holds.
    func events(fromZero: Bool) async throws -> any AsyncSequence<ImmichSyncEvent, any Error>
    /// Moves the cursor past `acks`.
    func acknowledge(_ acks: [String]) async throws
    /// The server's own preview of an asset.
    func preview(assetID: String) async throws -> Data
    /// One asset's own facts, for a Live Photo's motion part not in this pass's stream.
    func asset(id: String) async throws -> ImmichAssetDetail
}

/// The server, through one logged-in session.
nonisolated struct ImmichSessionSyncSource: ImmichSyncSource {
    let client: ImmichClient
    let token: String

    func events(fromZero: Bool) async throws -> any AsyncSequence<ImmichSyncEvent, any Error> {
        try await client.syncEvents(token: token, fromZero: fromZero)
    }

    func acknowledge(_ acks: [String]) async throws {
        try await client.acknowledge(acks, token: token)
    }

    func preview(assetID: String) async throws -> Data {
        try await client.preview(assetID: assetID, token: token)
    }

    func asset(id: String) async throws -> ImmichAssetDetail {
        try await client.asset(id: id, token: token)
    }
}

/// What the sync reports to its account's owner as it goes. A listing pass reports, in this
/// order: its server answered (once, as soon as its first batch is applied and acknowledged),
/// its listing was applied to the stream's end, and its outcome; between them, how far its
/// listing is after each batch it applied. The walk over the rows owed the server's images,
/// which runs beside the listing passes (ADR 0046 §5), reports how far it is after each page
/// it fetched (`progress(.images)`) and that it ended.
nonisolated enum ImmichSyncReport: Equatable, Sendable {
    case answered
    case progress(ImmichAccountStatus.SyncProgress)
    case listed
    case ended(ImmichSyncPassOutcome)
    /// The walk over the rows owed the server's images ended, whatever it came to.
    case walkEnded
}

/// What one sync pass did.
nonisolated enum ImmichSyncPassOutcome: Equatable, Sendable {
    /// The stream was applied to its end (`SyncCompleteV1`). `full` is a resync the account
    /// owed, read from zero, whose completion proved every unlisted row deleted.
    case synced(listed: Int, deleted: Int, full: Bool)
    /// The server could not be read; nothing past the last applied batch was acknowledged,
    /// so the next pass replays it.
    case serverFailed(ImmichClientError)
    /// The Store could not apply a batch; it was not acknowledged.
    case catalogFailed
    /// The server reset the cursor again during the resync its first reset started.
    case resetLoop
    /// The root could not get or keep a listing lease: it was not available, or another
    /// owner took its listing. Nothing says when it can again, so the pass is retried.
    case noLease
    /// The pass's loop was cancelled: it is being torn down, and no pass follows.
    case stopped
}

/// Immich catalog sync guide
///
/// One owner per account keeps its root in step with its server's sync stream (ADR 0046
/// §5), the counterpart of `CameraCatalogSync`. A pass reads the stream from the
/// session's cursor and applies it to the Store in batches under a listing lease; each
/// batch's lines are acknowledged only after the Store has applied it, so a crash or a
/// dropped connection replays a batch rather than losing one.
///
/// What a line means for the catalog:
/// - an image or video asset in the timeline or the archive is a row at
///   `<asset id>/<original file name>`;
/// - one in Immich's trash is the same row, hidden by its source, with its overlay kept;
/// - one in the locked folder is never synced: a row it had is purged;
/// - a Live Photo's motion part (`hidden`) is a row in its still's folder, listed with the
///   still that links it and named by its own asset ID; a row the video had in a folder of
///   its own, before it was a motion part, goes;
/// - `AssetDeleteV1` purges the asset's rows: proof of deletion;
/// - `SyncResetV1` means the server lost this cursor's history: a full resync is recorded
///   as owed in the catalog before the reset is acknowledged (as it is when a new session
///   begins, `ImmichAccounts`). While one is owed, every pass asks the server to discard
///   the cursor (`reset: true`) and reads the stream from zero, so a resync that dropped
///   after acknowledging some batches is never resumed from them. The pass that reaches the
///   end purges every row it did not list and settles the debt in one Store transaction.
///
/// Four loops, each woken by its own newest-wins doorbell (ADR 0032), so none waits on
/// another's work:
/// - the listing passes (`run()`, rung by `requestSync()`): the stream applied, then the
///   mirrors paired. Passes never overlap, and a request during one is one more pass.
/// - the walk over every row owed the server's images, in path order (`run()` hosts it beside
///   the passes): rung by each pass that synced. A walk on a large account takes hours, so a
///   pass never waits for one: a poll's ring during a walk lists the stream's new lines at
///   once, and the walk carries on from where it was. A pass that rings it during a walk is
///   one more walk after it, which reads only the rows still owed.
/// - the fetch of the rows on screen (`runVisible()`).
/// - the download of the originals of the rows on screen the server has said it has no images
///   of (`runOriginalsOnScreen()`), through the window's materializer at the loupe's priority,
///   so Otos renders them: rung after each fetch for the screen, each walk and each pass that
///   answered. Only this loop downloads originals; the walk never does.
/// A pass and a walk share nothing but the Store: each image is stamped with the size and
/// date of the row it was fetched for, so a row a pass changes mid-walk stays owed.
///
/// Every doorbell is rung from anywhere, outside the actor, so each ring is counted in the
/// step that makes it (`RequestCount`; `OwnerActivity.request()` would count it only once a
/// hop onto the actor landed) against the rings a pass, walk, fetch or download run that
/// succeeded has answered: the sync owes nothing while every ring is answered and nothing runs
/// (`QuiescentOwner`). A pass that synced rings the walk before it ends, so the sync never
/// reads as caught up between the two. One that failed answers nothing (ADR 0032 rule 4): its
/// ring stays owed until one that succeeds, which the account's retry or poll rings
/// (`ImmichAccounts`), so a server that does not answer keeps the account owing its sync
/// rather than reading as caught up.
actor ImmichCatalogSync: QuiescentOwner {
    /// Lines applied per Store transaction, and acknowledged together after it.
    static let batchSize = 500

    let rootPath: LibraryRootPath
    private let source: any ImmichSyncSource
    private let store: CatalogStore
    /// Reads a volume's free space for the floor its products keep (ADR 0027).
    private let volumeCapacity: VolumeCapacityReader
    /// Runs the mirror pairing's write walk one heavy load at a time with the other owners'.
    private let admission: LoadAdmission
    private let doorbell: AsyncStream<Void>
    private let ring: AsyncStream<Void>.Continuation
    /// This account's rows now on screen: their images are asked for ahead of the walk, which
    /// goes in path order over every row owed them (`runVisible`).
    private let visibleRows = Mutex<[MediaAssetID]>([])
    /// Rung when the rows on screen change, and when a listing batch lands, which can make a
    /// row on screen owed its images (listed, or sized by a later line).
    private let visibleDoorbell: AsyncStream<Void>
    private let visibleRing: AsyncStream<Void>.Continuation
    /// Rung by each listing pass that synced: the rows it listed or changed can be owed the
    /// server's images, and a walk that failed is tried again.
    private let walkDoorbell: AsyncStream<Void>
    private let walkRing: AsyncStream<Void>.Continuation
    /// The window's materializer, through which the rows on screen whose server has no images
    /// of them have their originals downloaded, as the loupe's are (`runOriginalsOnScreen`); nil
    /// downloads none.
    private let originals: (any MaterializationRequesting)?
    /// Rung after each fetch for the rows on screen and each walk, either of which can find a
    /// row the server has no images of, and after each pass that answered, after which a server
    /// that failed a download answers again.
    private let originalsDoorbell: AsyncStream<Void>
    private let originalsRing: AsyncStream<Void>.Continuation
    /// Rings of each doorbell, and the newest ring a pass, walk, fetch or download run that
    /// succeeded answered.
    private nonisolated let syncRequests = RequestCount()
    private nonisolated let walkRequests = RequestCount()
    private nonisolated let visibleRequests = RequestCount()
    private nonisolated let originalsRequests = RequestCount()
    private var syncsAnswered: UInt64 = 0
    private var walksAnswered: UInt64 = 0
    private var visibleAnswered: UInt64 = 0
    private var originalsAnswered: UInt64 = 0
    /// The rows whose original the server answered it does not have (a 404), with the size it
    /// was asked at: the screen's loop does not ask for them again in this process unless the
    /// listing changes the file, an answer asking again would only repeat.
    private var originalsAbsent: [MediaAssetID: Int64] = [:]
    /// Listing batches this sync applied that changed the catalog: each can list an asset a
    /// library file pairs with, or a file a mirror is learned from (ADR 0054).
    private var listingsApplied: UInt64 = 0
    /// The inputs the last mirror walk that did not fail started from; nil until one has
    /// this session. While they stand, nothing a walk reads has moved, so none is owed.
    private var mirrorsCovered: MirrorInputs?
    let activity = OwnerActivity(owner: "immichSync")

    /// What a mirror walk reads that can move between passes: the libraries' paths
    /// (`CatalogStore.libraryNamespaceRevision`, which their sizes and dates move too), and
    /// this account's listing. A pair is by path alone, so a digest is not among them: whether
    /// a pair is one photo is the catalog's triggers' to decide in each write (schema v79, v85).
    private struct MirrorInputs: Equatable {
        let libraryNamespace: UInt64
        let listings: UInt64
    }

    init(
        rootPath: LibraryRootPath,
        source: any ImmichSyncSource,
        store: CatalogStore,
        volumeCapacity: @escaping VolumeCapacityReader,
        admission: LoadAdmission = LoadAdmission(isOpen: true),
        originals: (any MaterializationRequesting)? = nil
    ) {
        self.admission = admission
        self.rootPath = rootPath
        self.source = source
        self.store = store
        self.volumeCapacity = volumeCapacity
        self.originals = originals
        (doorbell, ring) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        (walkDoorbell, walkRing) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        (visibleDoorbell, visibleRing) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        (originalsDoorbell, originalsRing) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// The rows now on screen. This account's owed images among them are fetched at once,
    /// before any other row's (`runVisible`).
    nonisolated func showVisible(_ ids: [MediaAssetID]) {
        let mine = ids.filter { $0.libraryRootPath == rootPath }
        let changed = visibleRows.withLock { rows in
            defer { rows = mine }
            return rows != mine
        }
        if changed, !mine.isEmpty {
            visibleRequests.record()
            visibleRing.yield()
        }
    }

    /// The loop that fetches the images of the rows on screen, newest set first, until
    /// `finish()` or cancellation. It runs beside `run()`'s passes and walk, because the walk
    /// goes in path order over every row owed images: a row listed while on screen would wait
    /// for every row before it. A row both fetch is fetched at most twice, and both applies
    /// stamp the same source.
    func runVisible() async {
        for await _ in visibleDoorbell {
            guard !Task.isCancelled else {
                return
            }
            let taking = visibleRequests.value
            // The activity counts no request of its own here (the rings are counted in
            // `RequestCount`s): its pass is only the one running.
            activity.beginPass()
            let ids = visibleRows.withLock { $0 }
            if await fetchVisibleProducts(ids).answers {
                visibleAnswered = max(visibleAnswered, taking)
            }
            // A row on screen may have been listed without previews, or answered with a 404 by
            // this fetch: its original is the screen's to download.
            ringOriginalsOnScreen()
            activity.endPass(covering: nil)
            settleQuiescence()
        }
    }

    /// Asks for a pass. A request made while one runs is one more pass after it.
    nonisolated func requestSync() {
        syncRequests.record()
        ring.yield()
    }

    /// A ring of any doorbell that no pass, walk, fetch or download run that succeeded has
    /// answered yet.
    var holdsWork: Bool {
        syncRequests.value != syncsAnswered || walkRequests.value != walksAnswered
            || visibleRequests.value != visibleAnswered || originalsRequests.value != originalsAnswered
    }

    /// Rings the pass, as the account's poll does.
    func ringIdle() {
        requestSync()
    }

    /// Ends the loops after their current pass, walk and fetch.
    nonisolated func finish() {
        ring.finish()
        walkRing.finish()
        visibleRing.finish()
        originalsRing.finish()
    }

    /// The loop that downloads the originals of the rows on screen whose server has said it has
    /// no images of them (`downloadOriginalsOnScreen`), until `finish()` or cancellation. It runs
    /// beside `runVisible`, so a download, which takes minutes for a large video on a slow link,
    /// never holds back the server's images of the next screen.
    func runOriginalsOnScreen() async {
        for await _ in originalsDoorbell {
            guard !Task.isCancelled else {
                return
            }
            let taking = originalsRequests.value
            activity.beginPass()
            let ids = visibleRows.withLock { $0 }
            if await downloadOriginalsOnScreen(ids).answers {
                originalsAnswered = max(originalsAnswered, taking)
            }
            activity.endPass(covering: nil)
            settleQuiescence()
        }
    }

    /// Rings the loop for the screen's originals, when rows are on screen.
    private func ringOriginalsOnScreen() {
        guard !visibleRows.withLock({ $0.isEmpty }) else {
            return
        }
        originalsRequests.record()
        originalsRing.yield()
    }

    /// The listing passes and the walk over the rows owed the server's images, each its own
    /// loop, until `finish()` or cancellation; it returns once both have ended. `onReport`
    /// hears every report (`ImmichSyncReport`): each pass's, its outcome last before the next
    /// ring is read, and the walk's. A first sync of a large library takes minutes to list and
    /// hours to fetch its images; its passes go on at the poll's pace meanwhile.
    func run(onReport: @escaping @Sendable (ImmichSyncReport) async -> Void = { _ in }) async {
        await withDiscardingTaskGroup { group in
            // The walk is a child of this loop: it ends with it, and cancelling it cancels both.
            group.addTask { await self.runWalk(onReport: onReport) }
            await runPasses(onReport: onReport)
        }
    }

    /// One listing pass per doorbell ring. A pass that synced rings the walk before it ends,
    /// so the sync never reads as caught up while the walk it owes has not run.
    private func runPasses(onReport: @escaping @Sendable (ImmichSyncReport) async -> Void) async {
        for await _ in doorbell {
            guard !Task.isCancelled else {
                return
            }
            let taking = syncRequests.value
            activity.noteInput()
            activity.beginPass()
            let (outcome, answers) = await listingPass(onReport: onReport)
            if case .synced = outcome {
                walkRequests.record()
                walkRing.yield()
            }
            if answers {
                syncsAnswered = max(syncsAnswered, taking)
                // The server answered again: a download of the screen's that failed is asked for
                // again.
                ringOriginalsOnScreen()
            }
            activity.endPass(covering: nil)
            settleQuiescence()
            await onReport(.ended(outcome))
        }
    }

    /// One walk per doorbell ring, over every row owed the server's images as each page is
    /// read. A ring during a walk is one more walk after it: the walk under way is never
    /// restarted, and the next reads only the rows still owed, such as one a pass listed
    /// behind its cursor.
    private func runWalk(onReport: @escaping @Sendable (ImmichSyncReport) async -> Void) async {
        for await _ in walkDoorbell {
            guard !Task.isCancelled else {
                return
            }
            let taking = walkRequests.value
            let visibleTaking = visibleRequests.value
            activity.beginPass()
            if await fetchProducts(onReport: onReport).answers {
                walksAnswered = max(walksAnswered, taking)
                // The walk tried every row owed images, those on screen when it began among
                // them, so it answers the screen's rings from before it as well: one a failed
                // fetch left owed is answered by the next walk that succeeds.
                visibleAnswered = max(visibleAnswered, visibleTaking)
                // The walk never downloads an original, and it may have found a row on screen the
                // server has no images of: the screen's originals are asked for again.
                ringOriginalsOnScreen()
            }
            activity.endPass(covering: nil)
            settleQuiescence()
            await onReport(.walkEnded)
        }
    }

    /// One listing pass and then the walk it rings, in turn: the two loops' steps without
    /// their loops, for a caller that wants both settled before it reads the catalog. The
    /// outcome is the stream's; a product that could not be fetched stays owed and is asked
    /// for again by the next walk, and one the server says it does not have is not.
    /// `onReport` hears `answered`, `progress` and `listed`; the caller reports the outcome.
    func pass(onReport: @escaping @Sendable (ImmichSyncReport) async -> Void = { _ in }) async -> ImmichSyncPassOutcome {
        let outcome = await listingPass(onReport: onReport).outcome
        if case .synced = outcome {
            _ = await fetchProducts(onReport: onReport)
        }
        return outcome
    }

    /// One listing pass, and whether it answered the request it took up: its stream synced
    /// and its mirror walk did not fail. What failed stays owed for the next pass, and so does
    /// the request.
    private func listingPass(
        onReport: @escaping @Sendable (ImmichSyncReport) async -> Void
    ) async -> (outcome: ImmichSyncPassOutcome, answers: Bool) {
        var reports = PassReports(report: onReport)
        let outcome = await syncListing(reports: &reports)
        guard case .synced = outcome else {
            return (outcome, false)
        }
        await onReport(.listed)
        let mirrorsAnswered = await pairMirrors()
        return (outcome, mirrorsAnswered)
    }

    // MARK: - Mirrors (ADR 0054)

    /// Pairs every mirrored library file with the asset its server path names, then learns
    /// a server prefix for the files no known one explains, and pairs again when it learned
    /// one. It runs once the stream is applied, so every asset the pass listed is there to
    /// pair. It walks only when what it reads has moved since the last walk that did not fail
    /// (`MirrorInputs`): this account listed something, or a library's paths, sizes or dates
    /// changed; a pass with neither reads nothing (ADR 0032 rule 8). A read that fails pairs
    /// nothing new, is logged, and leaves the walk owed for the next pass; it returns whether
    /// the walk answered (held, or every read and write in it succeeded).
    ///
    /// Learning is bounded by facts, not time (ADR 0033): each round asks the server one path
    /// for each library with a file no prefix explains that has a candidate asset
    /// (`MirrorGateway.Probe.candidate`). A candidate whose path taught nothing is remembered
    /// as asked (`immich_mirror_asked`), and its library asks nothing more this pass; another
    /// round runs only while the prefixes the last one learned paired files. So a pass asks one
    /// path per prefix it learns, plus at most one per library it learns nothing for.
    private func pairMirrors() async -> Bool {
        let inputs = await MirrorInputs(libraryNamespace: store.libraryNamespaceRevision, listings: listingsApplied)
        guard inputs != mirrorsCovered else {
            OtosLog.catalog.noticeOperation("immich.mirror", phase: "held", fields: [
                "rootPath": rootPath.rawValue, "libraryNamespace": "\(inputs.libraryNamespace)",
                "listings": "\(inputs.listings)",
            ])
            return true
        }
        guard await walkMirrors() != nil else {
            return false
        }
        var answered = true
        var settled: Set<Int64> = []
        while true {
            let probes: [MirrorGateway.Probe]
            do {
                probes = try await store.backgroundReads.mirrorProbes(account: rootPath)
            } catch {
                OtosLog.catalog.errorOperation("immich.mirror", phase: "probeFailed", fields: [
                    "rootPath": rootPath.rawValue, "error": String(describing: error),
                ])
                return false
            }
            activity.read(rows: probes.count)
            var taught: [(probe: MirrorGateway.Probe, candidate: MirrorGateway.Candidate)] = []
            for probe in probes where !settled.contains(probe.libraryRootID) {
                guard let candidate = probe.candidate else {
                    continue
                }
                switch await learnMirror(probe, from: candidate) {
                case .learned:
                    taught.append((probe, candidate))
                case .refused:
                    settled.insert(probe.libraryRootID)
                case .failed:
                    answered = false
                    settled.insert(probe.libraryRootID)
                }
            }
            guard !taught.isEmpty else {
                break
            }
            guard let walk = await walkMirrors() else {
                return false
            }
            guard walk.paired > 0 else {
                // A confirmed prefix names its own candidate, so a file or an asset went, or was
                // paired elsewhere, between the probe and the walk: the candidates are
                // remembered as asked, and the next owed pass probes afresh.
                for learned in taught {
                    answered = await rememberAsked(learned.probe, learned.candidate) && answered
                }
                OtosLog.catalog.noticeOperation("immich.mirror", phase: "learnedPairedNothing", fields: [
                    "rootPath": rootPath.rawValue, "libraries": "\(taught.count)",
                ])
                break
            }
        }
        if answered {
            mirrorsCovered = inputs
        }
        return answered
    }

    /// One walk of every mirror's pairs (`CatalogStore.pairMirroredCopies`), one heavy load at
    /// a time; nil when it failed, which leaves the walk owed.
    private func walkMirrors() async -> MirrorWalk? {
        do {
            let walk = try await admission.run(.immichMirror) {
                try await store.backgroundReads.pairMirroredCopies(account: rootPath)
            }
            activity.wrote(walk.changed)
            return walk
        } catch is CancellationError {
            return nil
        } catch {
            OtosLog.catalog.errorOperation("immich.mirror", phase: "pairFailed", fields: [
                "rootPath": rootPath.rawValue, "error": String(describing: error),
            ])
            return nil
        }
    }

    /// What one request for a candidate's server path came to.
    private enum Learning {
        /// A new prefix was recorded for the library.
        case learned
        /// The server answered, its answer taught no new prefix, and the candidate is
        /// remembered as asked.
        case refused
        /// The server or the Store failed to answer: what the probe could not learn stays owed.
        case failed
    }

    /// Learns a prefix of a library's mirror from the server's path of the candidate's asset,
    /// which the asset's own checksum must confirm. A same-named file from another folder
    /// confirms nothing, and a prefix the library has already teaches nothing new: the
    /// candidate is remembered as asked, and the refusal is logged with its reason and the
    /// folders it compared, never a file's name.
    private func learnMirror(_ probe: MirrorGateway.Probe, from candidate: MirrorGateway.Candidate) async -> Learning {
        let fields = [
            "accountRootPath": rootPath.rawValue, "libraryRootPath": probe.libraryRootPath.rawValue,
            "assetID": candidate.assetID, "knownPrefixes": "\(probe.serverPrefixes.count)",
            "fileFolder": MirrorGateway.folder(of: candidate.relativePath.rawValue),
        ]
        let outcome: Result<String, MirrorGateway.Refusal>
        var serverFolder = ""
        do {
            let detail = try await source.asset(id: candidate.assetID)
            serverFolder = detail.originalPath.map(MirrorGateway.folder(of:)) ?? ""
            outcome = MirrorGateway.prefix(of: detail.originalPath, for: candidate).flatMap { prefix in
                probe.serverPrefixes.contains(prefix) ? .failure(.knownPrefix) : .success(prefix)
            }
        } catch let ImmichClientError.refused(status) where status == 400 || status == 404 {
            // The server answered that it will not describe this asset: an answer, which
            // asking again would only repeat.
            outcome = .failure(.serverRefused(status: status))
        } catch {
            OtosLog.catalog.errorOperation("immich.mirror", phase: "pathReadFailed", fields: fields.merging([
                "error": String(describing: error),
            ]) { current, _ in current })
            return .failed
        }
        switch outcome {
        case let .success(prefix):
            do {
                try await store.recordMirror(account: rootPath, library: probe.libraryRootPath, serverPrefix: prefix)
            } catch {
                OtosLog.catalog.errorOperation("immich.mirror", phase: "recordFailed", fields: fields.merging([
                    "error": String(describing: error),
                ]) { current, _ in current })
                return .failed
            }
            OtosLog.catalog.noticeOperation("immich.mirror", phase: "learned", fields: fields.merging([
                "serverPrefix": prefix,
            ]) { current, _ in current })
            return .learned
        case let .failure(refusal):
            OtosLog.catalog.noticeOperation("immich.mirror", phase: "candidateRefused", fields: fields.merging(
                refusal.fields.merging(["serverFolder": serverFolder]) { current, _ in current }
            ) { current, _ in current })
            return await rememberAsked(probe, candidate) ? .refused : .failed
        }
    }

    /// Remembers that the server's path for `candidate` taught `probe`'s library nothing new;
    /// false when the Store failed to write it, which leaves the walk owed.
    private func rememberAsked(_ probe: MirrorGateway.Probe, _ candidate: MirrorGateway.Candidate) async -> Bool {
        do {
            try await store.recordMirrorAsked(account: rootPath, library: probe.libraryRootPath, candidate: candidate)
            return true
        } catch {
            OtosLog.catalog.errorOperation("immich.mirror", phase: "askedRecordFailed", fields: [
                "rootPath": rootPath.rawValue, "libraryRootPath": probe.libraryRootPath.rawValue,
                "error": String(describing: error),
            ])
            return false
        }
    }

    /// The stream applied to its end: from zero while a resync is owed, else from the
    /// cursor, which a reset the server sends turns into one resync from zero.
    private func syncListing(reports: inout PassReports) async -> ImmichSyncPassOutcome {
        let owed: SourceResyncDebt?
        do {
            owed = try await store.backgroundReads.sourceResyncOwed(rootPath: rootPath)
        } catch {
            OtosLog.catalog.errorOperation("catalog.immich.sync", phase: "resyncReadFailed", fields: [
                "rootPath": rootPath.rawValue, "error": String(describing: error),
            ])
            return .catalogFailed
        }
        switch await stream(resyncing: owed, reports: &reports) {
        case let .done(outcome):
            return outcome
        case let .resetRequested(debt):
            // The server's reset is acknowledged, so the cursor is gone already; a resync
            // that was owed and asked for `reset: true` is never answered with one.
            guard owed == nil else {
                return resetLoop()
            }
            switch await stream(resyncing: debt, reports: &reports) {
            case let .done(outcome):
                return outcome
            case .resetRequested:
                return resetLoop()
            }
        }
    }

    private func resetLoop() -> ImmichSyncPassOutcome {
        OtosLog.catalog.errorOperation("catalog.immich.sync", phase: "resetLoop", fields: [
            "rootPath": rootPath.rawValue,
        ])
        return .resetLoop
    }

    private enum StreamResult {
        case done(ImmichSyncPassOutcome)
        /// The server reset the cursor; the resync it owes is recorded and the reset
        /// acknowledged.
        case resetRequested(SourceResyncDebt)
    }

    /// One stream under one listing lease. `resyncing` reads it from zero, and its end
    /// purges every row it did not list and settles that debt.
    private func stream(resyncing debt: SourceResyncDebt?, reports: inout PassReports) async -> StreamResult {
        let scan: CatalogStore.ActiveScan
        do {
            scan = try await store.beginSourceListing(rootPath: rootPath)
        } catch {
            let outcome: ImmichSyncPassOutcome = Task.isCancelled ? .stopped : .noLease
            OtosLog.catalog.noticeOperation("catalog.immich.sync", phase: "noLease", fields: [
                "rootPath": rootPath.rawValue, "outcome": String(describing: outcome),
            ])
            return .done(outcome)
        }
        var tally = Tally()
        do {
            if let reset = try await read(fromZero: debt != nil, scan: scan, into: &tally, reports: &reports) {
                await store.endSourceListing(scan: scan)
                OtosLog.catalog.noticeOperation("catalog.immich.sync", phase: "reset", fields: [
                    "rootPath": rootPath.rawValue, "revision": "\(reset.revision)",
                ])
                return .resetRequested(reset)
            }
            if let debt, tally.completed {
                try await store.completeSourceResync(scan: scan, observedPaths: tally.observed, settling: debt)
            } else {
                await store.endSourceListing(scan: scan)
            }
        } catch {
            await store.endSourceListing(scan: scan)
            let outcome = Self.outcome(of: error)
            OtosLog.catalog.noticeOperation("catalog.immich.sync", phase: "failed", fields: [
                "rootPath": rootPath.rawValue,
                "outcome": String(describing: outcome),
                "error": String(describing: error),
            ])
            return .done(outcome)
        }
        OtosLog.catalog.noticeOperation("catalog.immich.sync", phase: "pass", fields: [
            "rootPath": rootPath.rawValue,
            "listed": "\(tally.observed.count)",
            "deleted": "\(tally.deleted)",
            "full": "\(debt != nil)",
            "completed": "\(tally.completed)",
        ])
        // A stream that ended before `SyncCompleteV1` was cut short: what it applied stays
        // applied and acknowledged, but the catalog is not current with the server.
        guard tally.completed else {
            return .done(.serverFailed(.malformedResponse))
        }
        return .done(.synced(listed: tally.observed.count, deleted: tally.deleted, full: debt != nil))
    }

    /// What a stream's applied batches established.
    private struct Tally {
        var observed: Set<MediaRelativePath> = []
        var deleted = 0
        var completed = false
    }

    /// Reads one stream to its end, applying it batch by batch. The resync the server owes
    /// when it reset the cursor: it is recorded as owed, then the reset is acknowledged, and
    /// nothing of the stream is applied after it. Nil when the stream had no reset.
    private func read(
        fromZero: Bool,
        scan: CatalogStore.ActiveScan,
        into tally: inout Tally,
        reports: inout PassReports
    ) async throws -> SourceResyncDebt? {
        var batch = Batch()
        var pass = PassMemory()
        for try await event in try await source.events(fromZero: fromZero) {
            await reports.answeredOnce()
            switch event {
            case let .reset(ack):
                guard let debt = try await store.requestSourceResync(rootPath: rootPath) else {
                    // The root is gone from the catalog: nothing is left to resync.
                    throw CancellationError()
                }
                try await source.acknowledge([ack])
                return debt
            case .complete:
                batch.add(event)
                tally.completed = true
            default:
                batch.add(event)
            }
            if batch.lineCount >= Self.batchSize {
                try await apply(&batch, pass: &pass, scan: scan, into: &tally)
                await reports.report(.progress(.listing(listed: tally.observed.count)))
            }
        }
        try await apply(&batch, pass: &pass, scan: scan, into: &tally)
        await reports.report(.progress(.listing(listed: tally.observed.count)))
        return nil
    }

    /// What a pass reports while it lists: its one report that its server answered — a line
    /// of its stream was read — and how far its listing is after each applied batch. Whether
    /// Otos could apply what the server said is the pass's outcome, not the server's reach,
    /// so a batch the Store refuses never shows the server as unreachable.
    private struct PassReports {
        let report: @Sendable (ImmichSyncReport) async -> Void
        private var answered = false

        init(report: @escaping @Sendable (ImmichSyncReport) async -> Void) {
            self.report = report
        }

        mutating func answeredOnce() async {
            guard !answered else {
                return
            }
            answered = true
            await report(.answered)
        }
    }

    /// Applies the batch to the Store, then acknowledges its lines, then empties it. A
    /// still that links a motion part lists it in the still's folder, from the motion's
    /// own line in this pass, or else from the server (ADR 0046 §2). A motion part the
    /// server refuses to describe leaves its still listed alone, so one asset never holds
    /// back every pass.
    private func apply(
        _ batch: inout Batch,
        pass: inout PassMemory,
        scan: CatalogStore.ActiveScan,
        into tally: inout Tally
    ) async throws {
        pass.remember(batch)
        var motions: [String: ImmichAssetDetail] = [:]
        for motionID in batch.linkedMotions.sorted() {
            if let known = pass.motionDetail(motionID) {
                motions[motionID] = known
                continue
            }
            do {
                motions[motionID] = try await source.asset(id: motionID)
            } catch let ImmichClientError.refused(status) where status == 400 || status == 404 {
                // The server will not give this asset (Immich answers 400 for an asset the
                // session cannot read): the still is listed without it, and its next line
                // asks again.
                OtosLog.catalog.noticeOperation("catalog.immich.sync", phase: "motionRefused", fields: [
                    "rootPath": rootPath.rawValue, "assetID": motionID, "status": "\(status)",
                ])
            }
        }
        // A motion part's own line without its still in the batch refreshes the row it
        // already has in its still's folder, hidden as its still is. One the catalog does
        // not hold there yet is listed when its still is.
        let alone = Set(batch.motionLines.keys).subtracting(batch.linkedMotions)
        let existing = try await store.backgroundReads.sourceItemRows(alone, in: rootPath)
        let changes = batch.changes(motions: motions, existingMotions: existing)
        if !changes.isEmpty {
            try await store.applySourceListingChanges(changes, scan: scan)
            activity.wrote(changes.listed.count + changes.deletedSourceItems.count)
            // An asset listed or resized can pair with a library file: the mirror walk is owed.
            listingsApplied &+= 1
            // A row on screen may now be owed its images: listed, or sized by this batch.
            if !visibleRows.withLock({ $0.isEmpty }) {
                visibleRequests.record()
                visibleRing.yield()
            }
        }
        try await source.acknowledge(batch.acks)
        tally.observed.formUnion(changes.listed.map(\.file.relativePath))
        tally.deleted += changes.deletedSourceItems.count
        batch = Batch()
    }

    /// A server failure is reported as the server's; anything else the Store refused. A
    /// cancellation is the loop's teardown only when its task was cancelled: the Store
    /// refuses a lease the root can no longer keep with one too.
    private static func outcome(of error: any Error) -> ImmichSyncPassOutcome {
        switch error {
        case let error as ImmichClientError: .serverFailed(error)
        case let error as URLError: .serverFailed(.unreachable(error.code))
        case is CancellationError: Task.isCancelled ? .stopped : .noLease
        default: .catalogFailed
        }
    }

    /// What a pass has read of motion parts and sizes across its batches, so a still in
    /// a later batch than its motion's own lines lists the motion without asking the
    /// server again.
    private struct PassMemory {
        private var motionLines: [String: ImmichAsset] = [:]
        private var sizes: [String: Int64] = [:]

        mutating func remember(_ batch: Batch) {
            motionLines.merge(batch.motionLines) { _, newer in newer }
            sizes.merge(batch.sizes) { _, newer in newer }
        }

        /// The motion part's facts from its own line in this pass, with its size when that
        /// is here too; a size reported later reaches its row by its ID.
        func motionDetail(_ id: String) -> ImmichAssetDetail? {
            guard let line = motionLines[id], let created = line.fileCreatedAt, let modified = line.fileModifiedAt
            else {
                return nil
            }
            return ImmichAssetDetail(
                id: id, originalFileName: line.originalFileName, type: line.type,
                fileCreatedAt: created, fileModifiedAt: modified, fileSize: sizes[id],
                hasPreview: line.hasPreview, contentDigest: line.contentDigest, pathChecksum: line.pathChecksum
            )
        }
    }

    /// Lines read since the last apply, folded per asset: the newest line about an asset
    /// decides what it is, and an asset's size joins its row when both are in the batch.
    private struct Batch {
        /// Assets listed in a folder of their own: a still, or a video that is no motion part.
        private var listedByAsset: [String: ImmichAsset] = [:]
        /// Live Photo motion parts' own lines (`hidden`), by the motion's ID.
        private(set) var motionLines: [String: ImmichAsset] = [:]
        private(set) var sizes: [String: Int64] = [:]
        private var deletedAssets: Set<String> = []
        /// The newest ack of each line type: the cursor moves per type.
        private var acksByType: [String: String] = [:]
        private(set) var lineCount = 0

        var acks: [String] {
            acksByType.keys.sorted().compactMap { acksByType[$0] }
        }

        /// The motion parts the batch's stills link.
        var linkedMotions: Set<String> {
            Set(listedByAsset.values.compactMap(\.livePhotoVideoID))
        }

        /// The batch as catalog changes. Each listed still's folder is listed in full: the
        /// still, and the motion part it links (from `motions`), under its own name and ID.
        /// A still whose motion part the server would not describe is listed alone, its folder
        /// not in full, so the motion's row there keeps its overlay. A motion part's own
        /// folder is listed empty: a row the video had there, before it was a motion part,
        /// goes, and its row in its still's folder is the one that stays.
        func changes(
            motions: [String: ImmichAssetDetail],
            existingMotions: [String: SourceItemRow]
        ) -> SourceListingChanges {
            var listed: [SourceListedItem] = []
            var joined: Set<String> = []
            var completeFolders = Set(motionLines.keys)
            for id in existingMotions.keys.sorted() {
                // Only a row in its still's folder is refreshed in place; one in the motion's
                // own folder is the stray standalone row this batch removes.
                guard let row = existingMotions[id], let line = motionLines[id],
                      !row.relativePath.rawValue.hasPrefix("\(id)/")
                else {
                    continue
                }
                listed.append(ImmichCatalogSync.refreshedItem(line, at: row, size: sizes[id]))
                joined.insert(id)
            }
            for id in listedByAsset.keys.sorted() {
                guard let asset = listedByAsset[id] else {
                    continue
                }
                listed.append(ImmichCatalogSync.listedItem(for: asset, size: sizes[id]))
                joined.insert(id)
                guard let motionID = asset.livePhotoVideoID else {
                    completeFolders.insert(id)
                    continue
                }
                if let motion = motions[motionID] {
                    listed.append(ImmichCatalogSync.motionItem(
                        motion, in: asset, size: sizes[motionID] ?? motion.fileSize
                    ))
                    joined.insert(motionID)
                    completeFolders.insert(id)
                }
            }
            return SourceListingChanges(
                listed: listed,
                completeFolders: completeFolders.sorted(),
                sizesBySourceItem: sizes.filter { !joined.contains($0.key) },
                deletedSourceItems: deletedAssets.sorted()
            )
        }

        /// Folds one line in; its ack moves its type's cursor when the batch is applied.
        mutating func add(_ event: ImmichSyncEvent) {
            acksByType[event.lineType] = event.ack
            lineCount += 1
            switch event {
            case let .asset(asset, _):
                listAsset(asset)
            case let .assetDeleted(assetID, _):
                listedByAsset[assetID] = nil
                motionLines[assetID] = nil
                deletedAssets.insert(assetID)
            case let .exif(assetID, fileSize, _):
                if let fileSize {
                    sizes[assetID] = fileSize
                }
            case .reset, .complete, .ignored:
                // Nothing in the catalog: only the cursor moves.
                break
            }
        }

        private mutating func listAsset(_ asset: ImmichAsset) {
            switch (asset.type, asset.visibility) {
            case (.image, .locked), (.video, .locked):
                // The locked folder is never synced: a row an earlier pass made goes, and
                // with a still, its motion part.
                listedByAsset[asset.id] = nil
                motionLines[asset.id] = nil
                deletedAssets.insert(asset.id)
            case (.image, .timeline), (.image, .archive), (.video, .timeline), (.video, .archive):
                deletedAssets.remove(asset.id)
                listedByAsset[asset.id] = asset
                motionLines[asset.id] = nil
            case (.video, .hidden):
                // A Live Photo's motion part: listed in its still's folder when the still
                // is listed (ADR 0046 §2), never in a folder of its own, even one an earlier
                // line of this batch gave it.
                listedByAsset[asset.id] = nil
                motionLines[asset.id] = asset
            case (.image, .hidden), (.audio, _), (.other, _):
                // Only a motion part is hidden; audio and other types are never Otos
                // media (product rule).
                break
            }
        }
    }

    // MARK: - Source products (ADR 0046 §7)

    /// What a walk, or a fetch of the rows on screen, did.
    enum ProductFetchOutcome: Equatable, Sendable {
        /// Every owed row was tried; `made` got images, `unreadable` did not decode.
        case finished(made: Int, unreadable: Int)
        /// The server stopped answering; the rest stay owed.
        case serverFailed(made: Int)
        /// The images' volume is at its free-space floor (ADR 0027); the rest stay owed.
        case floorHeld(made: Int)
        /// The Store could not read the rows owed images or write a page of them; the
        /// rest stay owed.
        case catalogFailed(made: Int)

        /// Whether the walk or fetch answered what it was asked: every owed row tried, or held
        /// at the floor, a wait free space ends. A server or Store that failed answers nothing.
        var answers: Bool {
            switch self {
            case .finished, .floorHeld: true
            case .serverFailed, .catalogFailed: false
            }
        }
    }

    /// Rows read from the Store per page.
    static let productPageSize = 64

    /// The walk: fetches Immich's preview for every row owed the server's own images, a page
    /// at a time in path order, and writes Otos's two products from it, unstamped as a
    /// rendering (ADR 0035): the preview at the server's size, for a still, and the grid
    /// thumbnail drawn from it. One request per asset; Immich's separate thumbnail is never
    /// needed. Each page is read after the last one's path, as the catalog is then, so a row a
    /// pass lists ahead of the cursor during the walk is walked too. `onReport` hears how far
    /// it is after each page: the rows tried of those owed when it began, an exact count over
    /// the walk's own index; a count that failed is logged and reported as no total, never 0.
    func fetchProducts(
        onReport: @escaping @Sendable (ImmichSyncReport) async -> Void = { _ in }
    ) async -> ProductFetchOutcome {
        guard let directory = store.thumbnailDirectory else {
            return .finished(made: 0, unreadable: 0)
        }
        var tally = ProductTally()
        defer { activity.wrote(tally.made) }
        let owed: Int?
        do {
            owed = try await store.backgroundReads.sourceProductsOwedCount(rootPath: rootPath)
        } catch {
            OtosLog.thumbnails.errorOperation("immich.products", phase: "countFailed", fields: [
                "rootPath": rootPath.rawValue, "error": String(describing: error),
            ])
            owed = nil
        }
        if owed != 0 {
            OtosLog.thumbnails.noticeOperation("immich.products", phase: "walkBegan", fields: [
                "rootPath": rootPath.rawValue, "owed": owed.map { "\($0)" } ?? "unknown",
            ])
            await onReport(.progress(.images(done: 0, total: owed)))
        }
        var cursor: MediaRelativePath?
        while true {
            let page: [SourceProductCandidate]
            do {
                page = try await store.backgroundReads.sourceProductCandidates(
                    rootPath: rootPath, after: cursor, limit: Self.productPageSize
                )
                activity.read(rows: page.count)
            } catch {
                OtosLog.thumbnails.errorOperation("immich.products", phase: "readFailed", fields: [
                    "rootPath": rootPath.rawValue, "made": "\(tally.made)", "error": String(describing: error),
                ])
                return .catalogFailed(made: tally.made)
            }
            guard let last = page.last else {
                break
            }
            cursor = last.id.relativePath
            let stop = await fetch(page, into: directory, tally: &tally)
            await onReport(.progress(.images(done: tally.tried, total: owed)))
            if let stop {
                return stop
            }
        }
        OtosLog.thumbnails.noticeOperation("immich.products", phase: "finished", fields: [
            "rootPath": rootPath.rawValue, "made": "\(tally.made)", "unreadable": "\(tally.unreadable)",
            "refused": "\(tally.refused)",
        ])
        return .finished(made: tally.made, unreadable: tally.unreadable)
    }

    /// Fetches the server's images for those of `ids` owed them now, through the same fetch and
    /// apply as the walk: the floor, a refusal and a server not answering end it the
    /// same way, and what it did not fetch stays owed for the walk.
    func fetchVisibleProducts(_ ids: [MediaAssetID]) async -> ProductFetchOutcome {
        guard let directory = store.thumbnailDirectory, !ids.isEmpty else {
            return .finished(made: 0, unreadable: 0)
        }
        let owed: [SourceProductCandidate]
        do {
            owed = try await store.windowReads.sourceProductCandidates(rootPath: rootPath, among: ids)
        } catch {
            OtosLog.thumbnails.errorOperation("immich.products", phase: "visibleReadFailed", fields: [
                "rootPath": rootPath.rawValue, "error": String(describing: error),
            ])
            return .catalogFailed(made: 0)
        }
        guard !owed.isEmpty else {
            return .finished(made: 0, unreadable: 0)
        }
        // The screen's order: the rows the user looks at first get their images first.
        let order = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let ordered = owed.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
        let started = ContinuousClock.now
        var tally = ProductTally()
        let stop = await fetch(ordered, into: directory, tally: &tally)
        OtosLog.thumbnails.noticeOperation("immich.products", phase: "visibleFinished", fields: [
            "rootPath": rootPath.rawValue, "visible": "\(ids.count)", "owed": "\(owed.count)",
            "made": "\(tally.made)", "refused": "\(tally.refused)", "unreadable": "\(tally.unreadable)",
            "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: started))",
        ])
        return stop ?? .finished(made: tally.made, unreadable: tally.unreadable)
    }

    /// What one run of the screen's originals did.
    enum ScreenOriginalsOutcome: Equatable, Sendable {
        /// Every row on screen without images was downloaded or found local, or the rest were
        /// left to the next run because a newer ring waits.
        case finished(downloaded: Int)
        /// The staging volume is at its free-space floor (ADR 0027); the rest are not asked for.
        case floorHeld(downloaded: Int)
        /// A download failed: the server did not answer it or refused it other than with a 404.
        /// The rest are not asked for, and the next pass that answers asks again.
        case failed(downloaded: Int)
        /// The Store could not read which rows on screen have no images.
        case catalogFailed

        /// Whether the run answered what it was asked: every row tried, or held at the floor, a
        /// wait free space ends. A download or a read that failed answers nothing.
        var answers: Bool {
            switch self {
            case .finished, .floorHeld: true
            case .failed, .catalogFailed: false
            }
        }
    }

    /// Downloads the originals of those of `ids` the server has said it has no images of and
    /// that hold none of Otos's (ADR 0046 §7). Such a row is blank until a listing carries its
    /// thumbhash, which a busy server can take hours to write, so on screen it is the user's
    /// work: its original is asked of the window's materializer at the loupe's priority, as
    /// opening the row asks (`ensureLocal`); the account stages it and offers it to enrichment,
    /// which renders Otos's products from it (`CatalogStore.originalBecameLocal`), and they
    /// replace nothing shown (APP-015). One download at a time, in the screen's order, under the
    /// free-space floor of the staging volume. As in the walk, a 404 is the server's answer
    /// about one asset, which is skipped and not asked again in this process while its file is
    /// the same, and any other failure ends the run. A row off screen is never asked for, and
    /// neither is one whose original is local already: enrichment renders it.
    func downloadOriginalsOnScreen(_ ids: [MediaAssetID]) async -> ScreenOriginalsOutcome {
        guard let originals, !ids.isEmpty else {
            return .finished(downloaded: 0)
        }
        let taking = originalsRequests.value
        let rows: [SourceProductCandidate]
        do {
            rows = try await store.windowReads.sourceRowsWithoutImages(rootPath: rootPath, among: ids)
        } catch {
            OtosLog.mediaIO.errorOperation("immich.screenOriginal", phase: "readFailed", fields: [
                "rootPath": rootPath.rawValue, "error": String(describing: error),
            ])
            return .catalogFailed
        }
        activity.read(rows: rows.count)
        guard !rows.isEmpty else {
            return .finished(downloaded: 0)
        }
        let order = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let ordered = rows.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
        let started = ContinuousClock.now
        var ledger = FreeSpaceLedger()
        var downloaded = 0
        for row in ordered {
            // A newer ring waits: the next run reads the screen as it is then.
            guard originalsRequests.value == taking else {
                break
            }
            guard originalsAbsent[row.id] != row.byteSize,
                  await originals.locality(of: row.id) != .local
            else {
                continue
            }
            let reported = await Self.reportedCapacity(of: rootPath.url, volumeCapacity)
            guard ledger.admit(row.byteSize, reported: reported) else {
                OtosLog.mediaIO.noticeOperation("immich.screenOriginal", phase: "floorHeld", fields: [
                    "rootPath": rootPath.rawValue, "downloaded": "\(downloaded)", "bytes": "\(row.byteSize)",
                ])
                return .floorHeld(downloaded: downloaded)
            }
            OtosLog.mediaIO.noticeOperation("immich.screenOriginal", phase: "requested", fields: [
                "relativePath": row.id.relativePath.rawValue, "reason": "onScreenServerHasNoImages",
                "bytes": "\(row.byteSize)",
            ])
            let outcome = await originals.ensureLocal(MaterializationCoordinator.Request(
                id: row.id, sourceSize: row.byteSize, isVideo: row.kind == .video, priority: .interactive
            ))
            // What landed stays counted against the floor; a download that brought nothing gives
            // its bytes back.
            ledger.settle(committed: row.byteSize, landed: outcome.isLocal ? row.byteSize : 0)
            if outcome == .notMaterialized(.absentAtSource) {
                // The server's answer about this asset, as a 404 for a preview is: it is skipped
                // and remembered, and the rest are still downloaded.
                originalsAbsent[row.id] = row.byteSize
                OtosLog.mediaIO.noticeOperation("immich.screenOriginal", phase: "absentAtSource", fields: [
                    "relativePath": row.id.relativePath.rawValue,
                ])
                continue
            }
            guard outcome.isLocal else {
                OtosLog.mediaIO.noticeOperation("immich.screenOriginal", phase: "failed", fields: [
                    "relativePath": row.id.relativePath.rawValue, "outcome": String(describing: outcome),
                    "downloaded": "\(downloaded)",
                ])
                return .failed(downloaded: downloaded)
            }
            downloaded += 1
        }
        OtosLog.mediaIO.noticeOperation("immich.screenOriginal", phase: "finished", fields: [
            "rootPath": rootPath.rawValue, "visible": "\(ids.count)", "withoutImages": "\(rows.count)",
            "downloaded": "\(downloaded)", "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: started))",
        ])
        return .finished(downloaded: downloaded)
    }

    private struct ProductTally {
        /// Rows whose images the Store stored.
        var made = 0
        var unreadable = 0
        /// Assets whose preview the server answered it does not have.
        var refused = 0

        /// Rows this walk is done with: made, unreadable, or answered absent.
        var tried: Int {
            made + unreadable + refused
        }
    }

    /// What one page fetched, kept until it is applied.
    private struct ProductPage {
        var results: [EnrichmentResult] = []
        /// Rows the server answered it has no preview of.
        var absent: [MediaRelativePath] = []
    }

    /// One page of owed rows: each preview fetched and staged, then the page applied in
    /// one batch. A stop — the floor, or the server not answering — applies what was
    /// fetched and ends the walk or fetch.
    private func fetch(
        _ candidates: [SourceProductCandidate],
        into directory: URL,
        tally: inout ProductTally
    ) async -> ProductFetchOutcome? {
        var page = ProductPage()
        // The volume's figure is read once a page and each image counted against it through a
        // ledger (ADR 0027): the figure is CacheDelete's, about 15 ms of CPU a read, and a read
        // an image was one a megabyte.
        var ledger = FreeSpaceLedger()
        var reported = await Self.reportedCapacity(of: directory, volumeCapacity)
        for candidate in candidates {
            defer { reported = nil }
            guard ledger.admit(Self.productBytes, reported: reported) else {
                if let failed = await applyProducts(page, tally: &tally) {
                    return failed
                }
                OtosLog.thumbnails.noticeOperation("immich.products", phase: "floorHeld", fields: [
                    "rootPath": rootPath.rawValue, "made": "\(tally.made)",
                ])
                return .floorHeld(made: tally.made)
            }
            let data: Data
            do {
                data = try await source.preview(assetID: candidate.sourceItemID)
            } catch ImmichClientError.refused(status: 404) {
                // The server answered that it has no preview of this asset: recorded, so no
                // walk asks again until a listing says the server has made one, and the
                // rest are still fetched. Any other refusal (a 5xx, a 429) is the server
                // failing now, not an answer about the asset, and ends the walk or fetch below.
                page.absent.append(candidate.id.relativePath)
                tally.refused += 1
                OtosLog.thumbnails.noticeOperation("immich.products", phase: "refused", fields: [
                    "relativePath": candidate.id.relativePath.rawValue, "status": "404",
                ])
                continue
            } catch {
                if let failed = await applyProducts(page, tally: &tally) {
                    return failed
                }
                OtosLog.thumbnails.noticeOperation("immich.products", phase: "serverFailed", fields: [
                    "rootPath": rootPath.rawValue, "made": "\(tally.made)", "error": String(describing: error),
                ])
                return .serverFailed(made: tally.made)
            }
            if let result = await Self.products(from: data, for: candidate, in: directory) {
                page.results.append(result)
            } else {
                tally.unreadable += 1
            }
        }
        return await applyProducts(page, tally: &tally)
    }

    /// Applies a page's images and records the rows the server has none of. Nil when both
    /// were written; a failed write is logged and ends the walk or fetch, its rows still owed.
    private func applyProducts(_ page: ProductPage, tally: inout ProductTally) async -> ProductFetchOutcome? {
        if !page.results.isEmpty {
            switch await store.applyEnrichmentBatch(page.results) {
            case let .applied(count):
                tally.made += count
            case .writeFailed:
                OtosLog.thumbnails.errorOperation("immich.products", phase: "writeFailed", fields: [
                    "rootPath": rootPath.rawValue, "count": "\(page.results.count)",
                ])
                return .catalogFailed(made: tally.made)
            }
        }
        do {
            try await store.recordSourceProductsAbsent(page.absent, rootPath: rootPath)
        } catch {
            OtosLog.thumbnails.errorOperation("immich.products", phase: "absentWriteFailed", fields: [
                "rootPath": rootPath.rawValue, "count": "\(page.absent.count)", "error": String(describing: error),
            ])
            return .catalogFailed(made: tally.made)
        }
        return nil
    }

    /// What one asset's images are counted as against the free-space floor every background
    /// download keeps (ADR 0027).
    private static let productBytes: Int64 = 1_000_000

    /// The images' volume's free space, read off the actor: CacheDelete answers it over XPC.
    @concurrent
    private static func reportedCapacity(of directory: URL, _ volumeCapacity: VolumeCapacityReader) async -> Int64? {
        volumeCapacity(directory)
    }

    /// Decodes the server's preview and stages Otos's products from it, off the actor
    /// (`SourceProducts`). Nil, logged, when the data is no image.
    @concurrent
    static func products(
        from data: Data,
        for candidate: SourceProductCandidate,
        in directory: URL
    ) async -> EnrichmentResult? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            OtosLog.thumbnails.noticeOperation("immich.products", phase: "unreadable", fields: [
                "relativePath": candidate.id.relativePath.rawValue, "bytes": "\(data.count)",
            ])
            return nil
        }
        do {
            return try await SourceProducts.stage(
                image,
                for: candidate.id,
                kind: candidate.kind,
                byteSize: candidate.byteSize,
                contentModifiedAtSeconds: candidate.contentModifiedAtSeconds,
                in: directory
            )
        } catch {
            OtosLog.thumbnails.errorOperation("immich.products", phase: "stageFailed", fields: [
                "relativePath": candidate.id.relativePath.rawValue, "error": String(describing: error),
            ])
            return nil
        }
    }

    /// The row an asset is: `<asset id>/<original file name>` (ADR 0046 §2), so the folder
    /// is Immich's own name for it and the file name keeps export and drag naming right.
    static func listedItem(for asset: ImmichAsset, size: Int64?) -> SourceListedItem {
        let name = fileName(asset.originalFileName, fallback: asset.id)
        return SourceListedItem(
            file: ScannedMediaFile(
                relativePath: MediaRelativePath(rawValue: "\(asset.id)/\(name)"),
                name: name,
                contentTypeIdentifier: UTType(filenameExtension: (name as NSString).pathExtension)?.identifier,
                byteSize: size,
                createdAt: asset.fileCreatedAt,
                contentModifiedAt: asset.fileModifiedAt
            ),
            sourceItemID: asset.id,
            isInSourceTrash: asset.deletedAt != nil,
            sourceHasProducts: asset.hasPreview,
            sourceDigest: asset.contentDigest,
            sourcePathChecksum: asset.pathChecksum
        )
    }

    /// A Live Photo's motion part: `<still id>/<motion original file name>` (ADR 0046 §2),
    /// in its still's folder so the pairing rule (ADR 0041) pairs them, named by its own
    /// asset ID, and in the trash with its still.
    static func motionItem(_ motion: ImmichAssetDetail, in still: ImmichAsset, size: Int64?) -> SourceListedItem {
        let name = fileName(motion.originalFileName, fallback: motion.id)
        return SourceListedItem(
            file: ScannedMediaFile(
                relativePath: MediaRelativePath(rawValue: "\(still.id)/\(name)"),
                name: name,
                contentTypeIdentifier: UTType(filenameExtension: (name as NSString).pathExtension)?.identifier,
                byteSize: size,
                createdAt: motion.fileCreatedAt,
                contentModifiedAt: motion.fileModifiedAt
            ),
            sourceItemID: motion.id,
            isInSourceTrash: still.deletedAt != nil,
            sourceHasProducts: motion.hasPreview,
            sourceDigest: motion.contentDigest,
            sourcePathChecksum: motion.pathChecksum
        )
    }

    /// A row the catalog already holds, refreshed from its asset's own line where it lives:
    /// a motion part whose line came without its still's. It keeps its name and its source's
    /// hidden state, which its still's line decides.
    static func refreshedItem(_ asset: ImmichAsset, at row: SourceItemRow, size: Int64?) -> SourceListedItem {
        let name = row.relativePath.fileName
        return SourceListedItem(
            file: ScannedMediaFile(
                relativePath: row.relativePath,
                name: name,
                contentTypeIdentifier: UTType(filenameExtension: (name as NSString).pathExtension)?.identifier,
                byteSize: size,
                createdAt: asset.fileCreatedAt,
                contentModifiedAt: asset.fileModifiedAt
            ),
            sourceItemID: asset.id,
            isInSourceTrash: row.isInSourceTrash,
            sourceHasProducts: asset.hasPreview,
            sourceDigest: asset.contentDigest,
            sourcePathChecksum: asset.pathChecksum
        )
    }

    /// A file name that is one path component.
    static func fileName(_ original: String, fallback: String) -> String {
        let component = original.replacingOccurrences(of: "/", with: ":")
        return component.isEmpty || component == "." || component == ".." ? fallback : component
    }
}
