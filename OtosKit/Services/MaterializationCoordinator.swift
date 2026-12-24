import Foundation
import OSLog

/// Shared boundary every byte reader asks before it reads an original: where the bytes
/// are (`locality(of:)`), and a deliberate download when they are not local
/// (`materialize`, or `ensureLocal`, which does both).
nonisolated protocol MaterializationRequesting: Sendable {
    func materialize(_ request: MaterializationCoordinator.Request) async -> MaterializationResult
    func locality(of id: MediaAssetID) async -> OriginalLocality
}

/// An original Otos downloaded for one piece of work, as it was once its bytes were here.
nonisolated struct DownloadedOriginal: Equatable, Sendable {
    let id: MediaAssetID
    let state: OriginalFileState
}

/// What asking for a downloaded original's bytes to leave this Mac came to.
nonisolated enum EvictionOutcome: String, Equatable, Sendable {
    case evicted
    /// Its bytes had already left.
    case alreadyCloudOnly
    /// It is not the file that was downloaded: changed, replaced or gone. It is left alone.
    case changed
    /// Someone waits for its bytes, or its provider refused: a program has it open.
    case busy
    /// Nothing is evicted from a source that is no folder library, or as the app quits.
    case notAllowed
}

/// Where an original's bytes are right now (ADR 0046 §4). Transient, like the
/// `FileMaterializationStatus` it is read from: a reader still re-checks the file
/// synchronously right before it reads (ADR 0008).
nonisolated enum OriginalLocality: Equatable, Sendable {
    /// The bytes are on this Mac; reading them downloads nothing.
    case local
    /// The bytes are not here, and a deliberate transfer can bring them: a dataless
    /// cloud placeholder, or a staged original not yet copied from its source.
    case fetchable
    /// The bytes are not here, and their source sends them only for work the user is
    /// waiting on (`MaterializationCoordinator.Priority.isUserWork`): an Immich account's
    /// original, downloaded for a zoom, an edit, an export or a hand-off and never to
    /// enrich a library (ADR 0046 §4). Background and device work never asks for it.
    case fetchableForUserWork
    /// The original cannot be read or fetched: a missing in-place file, or an unreadable
    /// status.
    case unreachable

    /// Locality of a file read in place, from its `SF_DATALESS` status.
    static func inPlace(_ status: FileMaterializationStatus) -> OriginalLocality {
        switch status {
        case .materialized: .local
        case .dataless: .fetchable
        case .unknown: .unreachable
        }
    }

    /// Locality of a root's original. A root that stages its originals keeps them in an
    /// Otos folder that holds only what has been copied so far, so a file absent there is
    /// one the source has yet to send, not a missing original. Whether the source can
    /// send it now is the executor's answer (`deviceUnavailable`), not a guess here; whether
    /// it sends it for this work is the kind's (`sendsOriginalsOnlyForUserWork`).
    static func of(kind: LibraryRootKind?, status: FileMaterializationStatus) -> OriginalLocality {
        guard let kind, kind.stagesOriginals else {
            return inPlace(status)
        }
        guard status != .materialized else {
            return .local
        }
        return kind.sendsOriginalsOnlyForUserWork ? .fetchableForUserWork : .fetchable
    }

    /// Whether a transfer at `priority` may bring the bytes here.
    func isFetchable(at priority: MaterializationCoordinator.Priority) -> Bool {
        switch self {
        case .fetchable: true
        case .fetchableForUserWork: priority.isUserWork
        case .local, .unreachable: false
        }
    }
}

/// What `ensureLocal` found: the original is local, or why it is not.
nonisolated enum EnsureLocalOutcome: Equatable, Sendable {
    case local
    case unreachable
    case notMaterialized(MaterializationOutcome)
    /// The source sends this original only for the user's work, and the request was not
    /// (`OriginalLocality.fetchableForUserWork`). Nothing was asked of it.
    case userWorkOnly

    var isLocal: Bool {
        self == .local
    }
}

extension MaterializationRequesting {
    /// Makes an original's bytes local before a decode, a render, an export or a
    /// hand-off reads them: a deliberate transfer at the request's priority when it is
    /// fetchable, then its locality once more (ADR 0008). Each way it is not local logs its
    /// own phase: `unreachable` (the first look found no readable original),
    /// `userWorkOnly`, `notMaterialized` (the transfer failed) and `notLocalAfterFetch` (the
    /// transfer finished but the file is still not local). The caller still
    /// re-checks right before its read; this answer can go stale across its next await.
    @concurrent
    func ensureLocal(_ request: MaterializationCoordinator.Request) async -> EnsureLocalOutcome {
        switch await locality(of: request.id) {
        case .local:
            return .local
        case .unreachable:
            OtosLog.mediaIO.noticeOperation("original.ensureLocal", phase: "unreachable", fields: [
                "id": request.id.relativePath.rawValue,
            ])
            return .unreachable
        case .fetchableForUserWork where !request.priority.isUserWork:
            OtosLog.mediaIO.noticeOperation("original.ensureLocal", phase: "userWorkOnly", fields: [
                "id": request.id.relativePath.rawValue, "priority": "\(request.priority)",
            ])
            return .userWorkOnly
        case .fetchable, .fetchableForUserWork:
            let result = await materialize(request)
            guard result.isMaterialized else {
                OtosLog.mediaIO.noticeOperation("original.ensureLocal", phase: "notMaterialized", fields: [
                    "id": request.id.relativePath.rawValue, "outcome": result.outcome.diagnosticDescription,
                ])
                return .notMaterialized(result.outcome)
            }
        }
        // The transfer reported the bytes local; the file's own status confirms it, or names
        // what it is instead.
        let fetched = await locality(of: request.id)
        guard fetched == .local else {
            OtosLog.mediaIO.noticeOperation("original.ensureLocal", phase: "notLocalAfterFetch", fields: [
                "id": request.id.relativePath.rawValue, "locality": "\(fetched)",
            ])
            return .unreachable
        }
        return .local
    }
}

/// Whether the loupe and Compare may download an original they need: a cloud-only photo's
/// full-resolution decode, or a still with no stored preview. Always, except in a read-only
/// tour (`SmokeTour`), which shows only what is on this Mac or stored.
nonisolated enum PaneOriginalDownloads: Equatable, Sendable {
    case whenNeeded
    case never
}

/// The panes' requester in a read-only tour: locality is the shared coordinator's own
/// answer, and a download is never asked for (`MaterializationOutcome.refusedReadOnly`), so
/// the panes show the stored preview and nothing more.
nonisolated struct ReadOnlyOriginals: MaterializationRequesting {
    let coordinator: any MaterializationRequesting

    func materialize(_ request: MaterializationCoordinator.Request) async -> MaterializationResult {
        OtosLog.mediaIO.noticeOperation("original.download", phase: "refusedReadOnly", fields: [
            "id": request.id.relativePath.rawValue, "priority": "\(request.priority)",
        ])
        return MaterializationResult(outcome: .refusedReadOnly, rerequestCount: 0, elapsedMs: 0)
    }

    func locality(of id: MediaAssetID) async -> OriginalLocality {
        await coordinator.locality(of: id)
    }
}

/// Process-lifetime owner of every deliberate provider or device materialization.
///
/// Callers only register demand. One actor-owned supervisor performs priority selection
/// and physical admission after coalesced wakes, so background producers cannot make
/// enqueue cost grow with the library. Per-ID waiters carry their own priority: joining
/// interactive demand raises an active background transfer's effective priority without
/// pretending that the provider itself can reprioritize the already-issued request.
///
/// Each wake is a request a scheduling pass covers (`OwnerActivity`), so the coordinator
/// reports when it owes nothing (`QuiescentOwner`): every wake through admission, no transfer
/// in flight, and nothing pending but what an open provider breaker holds, whose cooldown is
/// then its wake.
actor MaterializationCoordinator: MaterializationRequesting, QuiescentOwner {
    /// `command` is user-commanded work nobody is watching on screen (Move to Trash
    /// downloading a dataless member). It outranks device and background so a library's
    /// enrichment backlog cannot starve it, is exempt from the background per-root cap,
    /// yields to interactive work, and — unlike interactive — runs under the bounded
    /// background `Persistence`, because no on-screen demand will ever cancel it.
    enum Priority: Int, Sendable, Comparable, CaseIterable {
        case background
        case device
        case command
        case interactive

        /// Demand-bounded priorities stop their transfer when the last waiter leaves.
        /// Background and device keep polling on purpose (ENR-008 wants those bytes).
        var cancelsWhenUnwaited: Bool {
            self == .interactive || self == .command
        }

        /// Work the user asked for: on screen (`interactive`) or commanded (`command`). A
        /// source that sends originals only for the user's work sends them for these.
        var isUserWork: Bool {
            self == .interactive || self == .command
        }

        static func < (lhs: Priority, rhs: Priority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    struct Request: Sendable, Equatable {
        let id: MediaAssetID
        let sourceSize: Int64?
        let isVideo: Bool
        let priority: Priority
    }

    struct AdmissionSnapshot: Equatable, Sendable {
        let priority: Priority?
        let rejections: [MaterializationAdmissionPolicy.Rejection: Int]
        let admitted: Int
        let pendingInteractive: Int
        let pendingCommand: Int
        let pendingDevice: Int
        let pendingBackground: Int
        let inFlight: Int
        let bytes: Int64
        let largeVideos: Int
        let effectiveInteractive: Int
        let backgroundByRoot: [LibraryRootPath: Int]
    }

    struct StateSnapshot: Equatable, Sendable {
        let pending: Int
        let inFlight: Int
        let waiters: Int
        let bytes: Int64
        let largeVideos: Int
        let effectiveInteractive: Int
        let backgroundByRoot: [LibraryRootPath: Int]
    }

    /// How a provider that counts its bytes says how far a transfer has come: the bytes
    /// received so far, and the size it is sending when it knows one. Called from any thread,
    /// as often as the provider counts; the coordinator keeps what would change a pane.
    typealias TransferReport = @Sendable (_ received: Int64, _ expected: Int64?) -> Void
    /// Takes the whole `Request`, not a bare URL: which provider can serve an asset
    /// is a typed fact about its root, and narrowing to a path forced the executor to
    /// re-derive it by string-matching — which silently sent every camera file to the
    /// cloud provider for the life of the MTP code (APP-018). `report` is the transfer's
    /// own; a provider that counts no bytes never calls it.
    typealias Executor = @Sendable (Request, _ report: @escaping TransferReport) async -> MaterializationResult
    typealias DiagnosticSink = @Sendable (AdmissionSnapshot?) -> Void

    private struct Waiter {
        let priority: Priority
        let requestedAt: ContinuousClock.Instant
        let continuation: CheckedContinuation<MaterializationResult, Never>
    }

    private struct PendingEntry {
        var request: Request
        var effectivePriority: Priority
        var waiters: [UInt64: Waiter]
        let enqueuedAt: ContinuousClock.Instant
    }

    private struct InFlightEntry {
        let request: Request
        var effectivePriority: Priority
        var waiters: [UInt64: Waiter]
        let estimatedBytes: Int64
        let dispatchedAt: ContinuousClock.Instant
        var task: Task<Void, Never>?
        /// Which dispatch this is, so a provider's late report for an earlier transfer of the
        /// same original is not taken for this one's.
        let transfer: UInt64
        /// How far the provider says it has come: its `progress` is nil until it reports,
        /// and always for a provider that counts no bytes.
        var meter: TransferMeter
        /// What this download committed to its volume's `FreeSpaceLedger`, once the task
        /// has read the volume's figure and been admitted; `nil` before that.
        var floorCommit: (volume: URL, bytes: Int64)?
    }

    private let store: CatalogStore
    private let executor: Executor
    /// The `SF_DATALESS` detector `locality(of:)` reads a file's status with: the one place
    /// that status decides where an original is (ADR 0046 §4).
    private let status: @Sendable (URL) -> FileMaterializationStatus
    /// Takes a file's bytes off this Mac (`FileMaterialization.evict`): the provider's, so a
    /// test stands in for it.
    private let evictFile: @Sendable (URL) throws -> Void
    /// Reads a volume's free space for the floor every background and device download
    /// keeps (ADR 0027). Injected because the floor is otherwise untestable.
    private let volumeCapacity: VolumeCapacityReader
    private let policy: MaterializationAdmissionPolicy
    private let diagnosticSink: DiagnosticSink?
    private let clock = ContinuousClock()
    private let wakeStream: AsyncStream<Void>
    private let wakeContinuation: AsyncStream<Void>.Continuation
    /// Wakes sent, and the newest one a scheduling pass has covered. The wake stream
    /// keeps only the newest value, so the counts — not the stream — say whether every
    /// registration, release and cancellation so far has been through admission.
    let activity = OwnerActivity(owner: "materialization")

    private var pendingByID: [MediaAssetID: PendingEntry] = [:]
    private var interactiveQueue: [MediaAssetID] = []
    private var commandQueue: [MediaAssetID] = []
    private var deviceQueue: [MediaAssetID] = []
    private var backgroundQueue: [MediaAssetID] = []
    private var inFlightByID: [MediaAssetID: InFlightEntry] = [:]
    /// One `FreeSpaceLedger` per volume with a committed download in flight, dropped when
    /// the last one settles, so the next stretch of downloads reads the figure afresh.
    private var ledgers: [URL: FreeSpaceLedger] = [:]

    private var inFlightCount = 0
    private var inFlightBytes: Int64 = 0
    /// The current run of downloads (`TransferRun`): those finished since the last moment
    /// nothing was pending or in flight, and their bytes, nil once one had no size on record.
    private var finishedInRun = 0
    private var finishedBytesInRun: Int64? = 0
    /// Device transfers currently handed to ImageCaptureCore. Capped at one by
    /// `MaterializationAdmissionPolicy.deviceConcurrency` because the framework serialises
    /// them anyway; counting them here is what lets the policy see that.
    private var inFlightDeviceCount = 0
    private var effectiveInteractiveCount = 0
    /// The rows on screen, in screen order, and as a set (`showOnScreen`): the window's newest
    /// viewport. A background request of one of these rows is the screen's download (ENR-018).
    private var onScreenOrder: [MediaAssetID] = []
    private var onScreen: Set<MediaAssetID> = []

    /// Subscribers to `landings()`, each a newest-wins doorbell.
    private var landingContinuations: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// Subscribers to `transfers()`, each given the newest snapshot.
    private var transferContinuations: [UUID: AsyncStream<[MediaAssetID: TransferProgress]>.Continuation] = [:]
    /// Providers' byte reports, in the order they were counted, applied by `reportTask`: a
    /// report arrives on the provider's own thread and reaches this actor only through here
    /// (ADR 0032 rule 5).
    private let reports: AsyncStream<TransferReading>
    private let reportContinuation: AsyncStream<TransferReading>.Continuation
    private var reportTask: Task<Void, Never>?
    private var nextTransfer: UInt64 = 0

    /// One byte report, stamped where it was counted.
    private struct TransferReading: Sendable {
        let id: MediaAssetID
        let transfer: UInt64
        let received: Int64
        let expected: Int64?
        let countedAt: ContinuousClock.Instant
    }

    private var supervisor: Task<Void, Never>?
    private var lastBlockedSnapshot: AdmissionSnapshot?
    private var isShuttingDown = false
    private var nextWaiter: UInt64 = 0

    // Per-root breaker for definite provider refusal (ETIMEDOUT). Two consecutive
    // `providerUnavailable` on one root at device/background priority open a 60s window
    // where further device/background admissions on that root report `providerBreakerOpen`
    // instead of dispatching and blocking a `backgroundPerRootCap` slot for 2s each.
    //
    // Invariant: interactive demand is never suppressed. A user click both must not be
    // dropped and is the cheapest probe that the provider recovered — an interactive
    // success closes the breaker, an interactive failure neither opens nor extends it.
    private var providerUnavailableStreakByRoot: [LibraryRootPath: Int] = [:]
    private var breakerOpenUntilByRoot: [LibraryRootPath: ContinuousClock.Instant] = [:]
    private var breakerWakeTask: Task<Void, Never>?
    private let breakerThreshold = 2
    private let breakerCooldown: Duration = .seconds(60)

    /// Whether a background download may start now (ADR 0057). A download a person, a command
    /// or a device waits on is never held. A transfer already running is not stopped: the
    /// provider's download goes on whatever Otos holds (see `cancelWaiter`).
    private let room: BackgroundRoom?
    private var roomObservation: BackgroundRoomObservation?
    /// Rings from the room's observer, counted as they ring, and the count a pass took up.
    private nonisolated let roomRings = RequestCount()
    private var roomRingsTaken: UInt64 = 0

    init(
        store: CatalogStore,
        executor: @escaping Executor,
        volumeCapacity: @escaping VolumeCapacityReader,
        policy: MaterializationAdmissionPolicy = .production,
        diagnosticSink: DiagnosticSink? = nil,
        status: @escaping @Sendable (URL) -> FileMaterializationStatus = FileMaterialization.status(of:),
        evictFile: @escaping @Sendable (URL) throws -> Void = FileMaterialization.evict,
        room: BackgroundRoom? = nil
    ) {
        self.evictFile = evictFile
        self.room = room
        self.store = store
        self.executor = executor
        self.status = status
        self.volumeCapacity = volumeCapacity
        self.policy = policy
        self.diagnosticSink = diagnosticSink
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wakeStream = stream
        wakeContinuation = continuation
        (reports, reportContinuation) = AsyncStream<TransferReading>.makeStream(bufferingPolicy: .unbounded)
    }

    func start() {
        guard supervisor == nil, !isShuttingDown else {
            return
        }
        supervisor = Task { [weak self] in
            await self?.runSupervisor()
        }
        // Held weakly across each wait for the next report; ends when shutdown finishes the
        // stream or the coordinator is gone.
        reportTask = Task { [weak self, reports] in
            for await reading in reports {
                guard let self else {
                    return
                }
                await apply(reading)
            }
        }
        // A change of the room's conditions is a ring of this owner's doorbell, from the
        // thread that delivers it: the next pass reads the room's hold again.
        roomObservation = room?.observe { [roomRings, wakeContinuation] in
            roomRings.record()
            wakeContinuation.yield()
        }
        wake()
    }

    func materialize(_ request: Request) async -> MaterializationResult {
        guard !isShuttingDown else {
            return .cancelled
        }
        start()
        nextWaiter &+= 1
        let token = nextWaiter
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                    return
                }
                register(
                    request,
                    token: token,
                    waiter: Waiter(
                        priority: request.priority,
                        requestedAt: clock.now,
                        continuation: continuation
                    )
                )
            }
        } onCancel: {
            Task { await self.cancelWaiter(token, for: request.id) }
        }
    }

    /// Asks the Store what the root is, then reads the file's status off this actor: it
    /// touches no coordinator state, and the status read is a filesystem call.
    @concurrent
    nonisolated func locality(of id: MediaAssetID) async -> OriginalLocality {
        let kind = await store.rootKind(for: id.libraryRootPath)
        return OriginalLocality.of(kind: kind, status: status(id.fileURL))
    }

    /// Has the provider take a downloaded original's bytes off this Mac, unless someone waits
    /// for them or the file is not the one that was downloaded. The provider refuses what it has
    /// not uploaded and what a program has open. A refusal changes nothing, so the owner may ask
    /// again later.
    func evict(_ original: DownloadedOriginal) async -> EvictionOutcome {
        let start = clock.now
        let id = original.id
        let kind = await store.rootKind(for: id.libraryRootPath)
        let outcome: EvictionOutcome
        var refusal = "none"
        if isShuttingDown || kind != .library {
            outcome = .notAllowed
        } else if hasTransfer(for: id) {
            outcome = .busy
        } else {
            (outcome, refusal) = await withTaskExecutorPreference(Self.evictionQueue) { [status, evictFile] in
                await Self.evict(original, status: status, evictFile: evictFile)
            }
        }
        OtosLog.mediaIO.noticeOperation("original.evict", phase: outcome.rawValue, fields: [
            "id": id.relativePath.rawValue, "bytes": "\(original.state.size)", "refusal": refusal,
            "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
        ])
        if outcome == .evicted {
            ringLandings()
        }
        return outcome
    }

    /// The outcome, and the provider's refusal when it gave one.
    @concurrent
    private nonisolated static func evict(
        _ original: DownloadedOriginal,
        status: @Sendable (URL) -> FileMaterializationStatus,
        evictFile: @Sendable (URL) throws -> Void
    ) async -> (EvictionOutcome, String) {
        let url = original.id.fileURL
        guard status(url) != .dataless else { return (.alreadyCloudOnly, "none") }
        guard FileMaterialization.fileState(of: url) == original.state else { return (.changed, "none") }
        do {
            try evictFile(url)
        } catch {
            let error = error as NSError
            let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError ?? error
            return (.busy, "\(cause.domain):\(cause.code)")
        }
        return status(url) == .dataless ? (.evicted, "none") : (.busy, "stillLocal")
    }

    private func ringLandings() {
        for continuation in landingContinuations.values {
            continuation.yield()
        }
    }

    /// Evictions block for up to seconds, so they run here and never on the cooperative pool.
    private nonisolated static let evictionQueue = DispatchQueue(
        label: "net.melisma.Otos.materialization.evict", qos: .utility
    )

    /// Rings each time a transfer this coordinator ran made an original local, or an eviction
    /// made one cloud-only, so a surface that shows where an original is (Info's `Original`
    /// row) reads it again. A ring names no file: the subscriber re-reads the one it shows, and a
    /// newer ring covers an older.
    func landings() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !isShuttingDown else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        landingContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeLandingContinuation(id) }
        }
        return stream
    }

    private func removeLandingContinuation(_ id: UUID) {
        landingContinuations[id] = nil
    }

    /// The transfers someone is waiting on (DES-086) — those at interactive priority — and
    /// how far each has come, newest snapshot first and then each change a pane would show:
    /// one starting or ending, and its provider's count reaching the next whole percent. A
    /// transfer whose provider counts nothing carries the size the catalog knows.
    func transfers() -> AsyncStream<[MediaAssetID: TransferProgress]> {
        let (stream, continuation) = AsyncStream<[MediaAssetID: TransferProgress]>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        guard !isShuttingDown else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        transferContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeTransferContinuation(id) }
        }
        continuation.yield(waitedTransfers())
        return stream
    }

    private func removeTransferContinuation(_ id: UUID) {
        transferContinuations[id] = nil
    }

    /// `transfers()`'s snapshot now.
    func waitedTransfers() -> [MediaAssetID: TransferProgress] {
        var waited: [MediaAssetID: TransferProgress] = [:]
        for (id, entry) in inFlightByID where entry.effectivePriority == .interactive {
            waited[id] = entry.meter.progress ?? TransferProgress(
                receivedBytes: nil,
                expectedBytes: entry.request.sourceSize
            )
        }
        return waited
    }

    private func publishTransfers() {
        guard !transferContinuations.isEmpty else {
            return
        }
        let snapshot = waitedTransfers()
        for continuation in transferContinuations.values {
            continuation.yield(snapshot)
        }
    }

    /// Applies one byte report to the transfer it counted, if that transfer is still the one
    /// in flight, and publishes it when a pane would show the change.
    private func apply(_ reading: TransferReading) {
        guard var entry = inFlightByID[reading.id], entry.transfer == reading.transfer else {
            return
        }
        let shown = entry.meter.progress
        let next = entry.meter.count(
            received: reading.received,
            expected: reading.expected ?? entry.request.sourceSize,
            at: reading.countedAt
        )
        let isVisible = shown.map { $0.isVisiblyBehind(next) } ?? true
        inFlightByID[reading.id] = entry
        if isVisible, entry.effectivePriority == .interactive {
            publishTransfers()
        }
    }

    func shutdown() async {
        guard !isShuttingDown else {
            if let supervisor {
                await supervisor.value
            }
            return
        }
        isShuttingDown = true
        breakerWakeTask?.cancel()
        breakerWakeTask = nil
        wakeContinuation.finish()
        for continuation in landingContinuations.values {
            continuation.finish()
        }
        landingContinuations = [:]
        reportContinuation.finish()

        let cancelled = MaterializationResult.cancelled
        for entry in pendingByID.values {
            entry.waiters.values.forEach { $0.continuation.resume(returning: cancelled) }
        }
        pendingByID.removeAll()
        interactiveQueue.removeAll()
        commandQueue.removeAll()
        deviceQueue.removeAll()
        backgroundQueue.removeAll()

        let operationTasks = inFlightByID.values.compactMap(\.task)
        for id in Array(inFlightByID.keys) {
            guard var entry = inFlightByID[id] else {
                continue
            }
            entry.waiters.values.forEach { $0.continuation.resume(returning: cancelled) }
            entry.waiters.removeAll()
            inFlightByID[id] = entry
        }
        operationTasks.forEach { $0.cancel() }
        supervisor?.cancel()

        for task in operationTasks {
            await task.value
        }
        if let supervisor {
            await supervisor.value
        }
        supervisor = nil
        if let reportTask {
            await reportTask.value
        }
        reportTask = nil
        for continuation in transferContinuations.values {
            continuation.finish()
        }
        transferContinuations = [:]

        // Every physical task completes through finishOperation(), which owns the
        // suppression close and incremental counter removal even during shutdown.
        precondition(inFlightByID.isEmpty)
        precondition(inFlightCount == 0)
        precondition(inFlightBytes == 0)
        precondition(inFlightLargeVideos == 0)
        precondition(inFlightDeviceCount == 0)
        precondition(effectiveInteractiveCount == 0)
        precondition(backgroundByRoot.isEmpty)
        publishUnblockedIfNeeded()
    }

    func stateSnapshot() -> StateSnapshot {
        StateSnapshot(
            pending: pendingByID.count,
            inFlight: inFlightCount,
            waiters: pendingByID.values.reduce(0) { $0 + $1.waiters.count }
                + inFlightByID.values.reduce(0) { $0 + $1.waiters.count },
            bytes: inFlightBytes,
            largeVideos: inFlightLargeVideos,
            effectiveInteractive: effectiveInteractiveCount,
            backgroundByRoot: backgroundByRoot
        )
    }

    /// The rows whose downloads are the screen's now, in screen order (`showOnScreen`).
    var screenRows: [MediaAssetID] {
        onScreenOrder
    }

    /// Whether a transfer of `id` is pending or running: a file that turns local now may be
    /// this coordinator's doing, not someone else's (`ScreenImages`' check that asking a
    /// provider for its image downloaded nothing).
    func hasTransfer(for id: MediaAssetID) -> Bool {
        pendingByID[id] != nil || inFlightByID[id] != nil
    }

    func queuedRequestCount() -> Int {
        pendingByID.count
    }

    /// True once every wake sent so far has been handled by a scheduling pass, so a
    /// caller can assert what admission decided — including that it started nothing —
    /// instead of guessing how long admission takes.
    var isQuiescent: Bool {
        !activity.isOwed
    }

    /// A transfer in flight, or a request pending that no open breaker holds back.
    var holdsWork: Bool {
        !inFlightByID.isEmpty || (!pendingByID.isEmpty && breakerOpenUntilByRoot.isEmpty)
            || roomRings.value != roomRingsTaken
    }

    /// Its backlog is enrichment's: background downloads of the originals the walk owes. Every
    /// wake handled and every pending or in-flight transfer at background priority — none a
    /// person waits on, a command needs or a device stages.
    var worksBacklog: Bool {
        activity.owesNothing
            && pendingByID.values.allSatisfy { $0.effectivePriority == .background && !isOnScreen($0.request) }
            && inFlightByID.values.allSatisfy { $0.effectivePriority == .background && !isOnScreen($0.request) }
    }

    /// What stops downloads now: the libraries whose provider's failures opened their breaker,
    /// until it closes, named so the surface can say which.
    func troubles() async -> [OwnerTrouble] {
        let now = clock.now
        let open = breakerOpenUntilByRoot.filter { $0.value > now }.keys.sorted { $0.rawValue < $1.rawValue }
        return open.isEmpty ? [] : [OwnerTrouble(.providerNotAnswering, sources: open)]
    }

    /// The current run of downloads: how many finished of how many asked, their bytes, and
    /// what the most pressing of them is for: the line `Making thumbnails` says of the
    /// downloads it waits on (ADR 0058); none while nothing is pending or in flight.
    func progress(for kinds: Set<ActivityKind>) async -> [ActivityKind: WorkProgress] {
        WorkProgress.each(of: kinds, transferRun())
    }

    private func transferRun() -> WorkProgress? {
        let asked = pendingByID.values.map { ($0.request, $0.effectivePriority) }
            + inFlightByID.values.map { ($0.request, $0.effectivePriority) }
        guard !asked.isEmpty else { return nil }
        let priorities = Set(asked.map(\.1))
        let purpose: TransferRun.Purpose = if priorities.contains(.interactive) {
            .openedItem
        } else if priorities.contains(.command) {
            .request
        } else {
            .background
        }
        let bytesAsked = asked.reduce(Int64?(0)) { sum, entry in
            entry.0.sourceSize.flatMap { size in sum.map { $0 + size } }
        }
        return .transfers(TransferRun(
            done: finishedInRun,
            total: finishedInRun + asked.count,
            bytesDone: bytesAsked == nil ? nil : finishedBytesInRun,
            bytesTotal: finishedBytesInRun.flatMap { done in bytesAsked.map { done + $0 } },
            purpose: purpose
        ))
    }

    /// The rows on screen now, in screen order. Which pending download gets a freed slot is
    /// decided at each admission against this list (late binding, research 2026-11-28): the
    /// screen's rows first, in screen order, so a scroll never leaves the new screen behind the
    /// rows it passed, and a transfer whose row leaves the screen counts as the backlog's from
    /// the next admission on.
    func showOnScreen(_ ids: [MediaAssetID]) {
        guard ids != onScreenOrder else {
            return
        }
        onScreenOrder = ids
        onScreen = Set(ids)
        wake()
    }

    /// Whether `request` is the download of a row on screen: background work the window shows
    /// now. An interactive, command or device request is never counted as the screen's.
    private func isOnScreen(_ request: Request) -> Bool {
        request.priority == .background && onScreen.contains(request.id)
    }

    /// Background transfers of rows not on screen, by root: what a root's background cap
    /// counts. Read from the transfers and the screen as they are now, so a transfer whose row
    /// scrolled away counts here at once.
    private var backgroundByRoot: [LibraryRootPath: Int] {
        inFlightByID.values.reduce(into: [:]) { counts, entry in
            if entry.request.priority == .background, !onScreen.contains(entry.request.id) {
                counts[entry.request.id.libraryRootPath, default: 0] += 1
            }
        }
    }

    private var inFlightLargeVideos: Int {
        inFlightByID.values.count { policy.isLargeVideo($0.request) }
    }

    /// The screen waits on downloads: a row on screen has one pending or in flight.
    private var screenDownloads: Bool {
        inFlightByID.values.contains { isOnScreen($0.request) }
            || backgroundQueue.contains { onScreen.contains($0) }
    }

    /// While the screen downloads, the backlog keeps the one transfer it has and starts no
    /// more (foreground gating, research 2026-11-28): every request issued to the provider is
    /// one more the screen's next request may wait behind, and the provider cannot reorder or
    /// cancel them. One stays so a screen download the provider never answers cannot stop the
    /// backlog for good.
    private var screenHoldsTheBacklog: Bool {
        guard screenDownloads else {
            return false
        }
        let backlogInFlight = inFlightByID.values.count {
            $0.request.priority == .background && !onScreen.contains($0.request.id)
        }
        return backlogInFlight >= 1
    }

    /// The order a pass offers a priority's pending requests in. Background requests of rows on
    /// screen come first, in screen order; the rest keep the order they were asked in.
    private func admissionOrder(for priority: Priority) -> [MediaAssetID] {
        let queued = queue(for: priority)
        guard priority == .background, !onScreen.isEmpty else {
            return queued
        }
        let pending = Set(queued)
        var seen: Set<MediaAssetID> = []
        let screen = onScreenOrder.filter { pending.contains($0) && seen.insert($0).inserted }
        return screen + queued.filter { !onScreen.contains($0) }
    }

    /// Nothing outside a request rings admission: a wake with nothing pending admits nothing.
    func ringIdle() {
        wake()
    }

    private func register(_ request: Request, token: UInt64, waiter: Waiter) {
        if var active = inFlightByID.removeValue(forKey: request.id) {
            let previous = active.effectivePriority
            active.waiters[token] = waiter
            active.effectivePriority = maximumPriority(in: active.waiters)
            adjustEffectiveInteractive(from: previous, to: active.effectivePriority)
            inFlightByID[request.id] = active
            if previous != active.effectivePriority, active.effectivePriority == .interactive {
                publishTransfers()
            }
            logLifecycle(
                phase: "joinedInFlight",
                request: request,
                effectivePriority: active.effectivePriority,
                isNotice: true
            )
            wake()
            return
        }

        if var entry = pendingByID.removeValue(forKey: request.id) {
            let previous = entry.effectivePriority
            entry.waiters[token] = waiter
            entry.effectivePriority = maximumPriority(in: entry.waiters)
            entry.request = Request(
                id: request.id,
                sourceSize: request.sourceSize ?? entry.request.sourceSize,
                isVideo: request.isVideo || entry.request.isVideo,
                priority: entry.effectivePriority
            )
            pendingByID[request.id] = entry
            if previous < entry.effectivePriority {
                removeFromQueue(request.id, priority: previous)
                appendToQueue(request.id, priority: entry.effectivePriority)
                logLifecycle(
                    phase: "promoted",
                    request: request,
                    effectivePriority: entry.effectivePriority,
                    isNotice: true
                )
            }
            wake()
            return
        }

        if pendingByID.isEmpty, inFlightByID.isEmpty {
            // A request while nothing is pending or in flight starts a run of its own.
            finishedInRun = 0
            finishedBytesInRun = 0
        }
        pendingByID[request.id] = PendingEntry(
            request: request,
            effectivePriority: request.priority,
            waiters: [token: waiter],
            enqueuedAt: clock.now
        )
        appendToQueue(request.id, priority: request.priority)
        logLifecycle(
            phase: "queued",
            request: request,
            effectivePriority: request.priority,
            isNotice: request.priority != .background
        )
        wake()
    }

    private func cancelWaiter(_ token: UInt64, for id: MediaAssetID) {
        if var pending = pendingByID.removeValue(forKey: id) {
            guard let waiter = pending.waiters.removeValue(forKey: token) else {
                pendingByID[id] = pending
                return
            }
            waiter.continuation.resume(returning: .cancelled)
            let previous = pending.effectivePriority
            if pending.waiters.isEmpty {
                removeFromQueue(id, priority: previous)
                logLifecycle(
                    phase: "cancelled",
                    request: pending.request,
                    effectivePriority: previous,
                    isNotice: previous != .background
                )
            } else {
                pending.effectivePriority = maximumPriority(in: pending.waiters)
                pending.request = Request(
                    id: pending.request.id,
                    sourceSize: pending.request.sourceSize,
                    isVideo: pending.request.isVideo,
                    priority: pending.effectivePriority
                )
                pendingByID[id] = pending
                if previous != pending.effectivePriority {
                    removeFromQueue(id, priority: previous)
                    appendToQueue(id, priority: pending.effectivePriority)
                }
            }
            wake()
            return
        }

        guard var active = inFlightByID.removeValue(forKey: id) else {
            return
        }
        guard let waiter = active.waiters.removeValue(forKey: token) else {
            inFlightByID[id] = active
            return
        }
        waiter.continuation.resume(returning: .cancelled)
        let previous = active.effectivePriority
        active.effectivePriority = maximumPriority(in: active.waiters, fallback: active.request.priority)
        adjustEffectiveInteractive(from: previous, to: active.effectivePriority)
        // An interactive transfer is a coordinated read that waits as long as the provider
        // does, so the last waiter leaving is the only thing that ends it early: cancelling
        // its task ends its wait. A command transfer is bounded, but its waiter leaving
        // means the command was withdrawn (an undone Move to Trash), so it stops too.
        //
        // What stopping ends depends on who moves the bytes. A cloud folder's provider
        // download continues regardless (we hold no handle on it, research 2026-07-14), and
        // the next request finds the file either materialized or worth watching again. An
        // Immich account's original is Otos's own HTTP transfer: cancelling ends it and
        // discards what arrived, so bandwidth goes to the original the user moved on to, and
        // a later visit downloads it again. Background entries keep polling on purpose —
        // ENR-008 wants those bytes whether or not anyone is still asking.
        if active.waiters.isEmpty, previous.cancelsWhenUnwaited, active.request.priority == previous {
            // Cancel only. The entry stays: the cancelled task still unwinds through
            // `finishOperation`, which is the one place that closes the Store
            // known-materialization suppression window (ARC-036), releases admission
            // accounting, and records the breaker outcome. Removing the entry here would
            // make that unwind a no-op and strand all three.
            active.task?.cancel()
            logLifecycle(
                phase: "abandonedByLastWaiter",
                request: active.request,
                effectivePriority: previous,
                isNotice: true
            )
        }
        inFlightByID[id] = active
        if previous == .interactive, active.effectivePriority != .interactive {
            publishTransfers()
        }
        wake()
    }

    private func runSupervisor() async {
        for await _ in wakeStream {
            if Task.isCancelled || isShuttingDown {
                break
            }
            let rings = roomRings.value
            if rings != roomRingsTaken {
                roomRingsTaken = rings
                activity.request()
            }
            schedulePass()
            settleQuiescence()
        }
    }

    private func schedulePass() {
        guard !isShuttingDown else {
            return
        }
        // A pass sees every state change made before it starts; a wake raised during
        // the pass gets a later pass.
        activity.endPass(covering: activity.beginPass())
        var admitted = 0
        var rejections: [MaterializationAdmissionPolicy.Rejection: Int] = [:]
        var held: BackgroundHold?
        defer { activity.heldBy = held }
        let selectedPriority = selectedPendingPriority()

        if let selectedPriority {
            for id in admissionOrder(for: selectedPriority) {
                guard let entry = pendingByID[id], !entry.waiters.isEmpty else {
                    removeFromQueue(id, priority: selectedPriority)
                    pendingByID[id] = nil
                    continue
                }
                let screenRow = isOnScreen(entry.request)
                // The breaker exists to stop a background storm on a dead provider — it must never
                // swallow a direct user action. An interactive request is both the thing the user
                // is waiting on and the cheapest probe of whether the provider recovered; suppressing
                // it left loupe and click-to-play silently dead for up to 60s with no way to retry.
                // ENR-008 and APP-023 both say background only.
                if entry.effectivePriority != .interactive,
                   isBreakerOpen(for: entry.request.id.libraryRootPath)
                {
                    rejections[.providerBreakerOpen, default: 0] += 1
                    continue
                }
                if entry.effectivePriority == .background, !screenRow, screenHoldsTheBacklog {
                    rejections[.screenFirst, default: 0] += 1
                    continue
                }
                // A row on screen is a download a person waits on, which the room never holds
                // (ADR 0057).
                if entry.effectivePriority == .background, !screenRow, let hold = room?.hold(for: .download) {
                    rejections[.machineHeld, default: 0] += 1
                    held = hold
                    continue
                }
                let snapshot = currentAdmissionSnapshot()
                if let rejection = policy.rejection(for: entry.request, inFlight: snapshot, onScreen: screenRow) {
                    rejections[rejection, default: 0] += 1
                    continue
                }
                removeFromQueue(id, priority: selectedPriority)
                pendingByID[id] = nil
                dispatch(entry)
                admitted += 1
            }
        } else if effectiveInteractiveCount > 0 {
            // No pending interactive waiter, but an in-flight transfer's effective
            // priority is interactive (a waiter joined it): device/background stay
            // deferred by design. Record that truthfully instead of falling through
            // to publishUnblockedIfNeeded, which would clear the blocked diagnostic
            // during exactly the starvation window it exists to expose.
            let deferred = commandQueue.count + deviceQueue.count + backgroundQueue.count
            if deferred > 0 {
                rejections[.interactivePriority] = deferred
            }
        }
        recordAdmission(priority: selectedPriority, rejections: rejections, admitted: admitted)
    }

    private func selectedPendingPriority() -> Priority? {
        if !interactiveQueue.isEmpty {
            return .interactive
        }
        if effectiveInteractiveCount > 0 {
            return nil
        }
        if !commandQueue.isEmpty {
            return .command
        }
        if !deviceQueue.isEmpty {
            return .device
        }
        return backgroundQueue.isEmpty ? nil : .background
    }

    private func dispatch(_ entry: PendingEntry) {
        // A transfer is this owner's read.
        activity.read(rows: 1)
        let request = entry.request
        let estimatedBytes = policy.estimatedBytes(request.sourceSize)
        let now = clock.now
        // Work nobody is looking at keeps the free-space floor; the photo on screen and
        // a command the user gave do not wait for it, but still commit their bytes so the
        // work that waits counts them.
        let floorApplies = entry.effectivePriority == .background || entry.effectivePriority == .device
        inFlightCount += 1
        inFlightBytes += estimatedBytes
        if request.priority == .device {
            inFlightDeviceCount += 1
        }
        if entry.effectivePriority == .interactive {
            effectiveInteractiveCount += 1
        }

        nextTransfer &+= 1
        let transfer = nextTransfer
        inFlightByID[request.id] = InFlightEntry(
            request: request,
            effectivePriority: entry.effectivePriority,
            waiters: entry.waiters,
            estimatedBytes: estimatedBytes,
            dispatchedAt: now,
            task: nil,
            transfer: transfer,
            meter: TransferMeter()
        )
        if entry.effectivePriority == .interactive {
            publishTransfers()
        }
        let readings = reportContinuation
        let report: TransferReport = { received, expected in
            readings.yield(TransferReading(
                id: request.id, transfer: transfer, received: received, expected: expected,
                countedAt: ContinuousClock.now
            ))
        }
        let executor = executor
        let volumeCapacity = volumeCapacity
        let store = store
        let task = Task { [weak self, request, executor, report, volumeCapacity, store] in
            guard !Task.isCancelled else {
                await self?.finishOperation(
                    request.id,
                    result: .cancelled,
                    providerFinishedAt: ContinuousClock().now
                )
                return
            }
            let reading = await Self.floorReading(
                volumeCapacity,
                for: request.id.libraryRootPath.url,
                readsCapacity: floorApplies
            )
            guard let admitted = await self?.commitDownload(request.id, reading: reading, waitsForFloor: floorApplies)
            else { return }
            guard admitted else {
                // Held at the floor, or no longer in flight (then this settles nothing).
                await self?.finishOperation(
                    request.id,
                    result: MaterializationResult(outcome: .insufficientLocalSpace, rerequestCount: 0, elapsedMs: 0),
                    providerFinishedAt: ContinuousClock().now
                )
                return
            }
            await store.beginKnownMaterialization(for: request.id)
            let result = await executor(request, report)
            await store.endKnownMaterialization(for: request.id, success: result.isMaterialized)
            await self?.finishOperation(
                request.id,
                result: result,
                providerFinishedAt: ContinuousClock().now
            )
        }
        inFlightByID[request.id]?.task = task

        let queueWaitMs = DiagnosticsTiming.milliseconds(from: entry.enqueuedAt, to: now)
        let currentInFlight = inFlightCount
        let currentBytes = inFlightBytes
        let sameRootBackground = backgroundByRoot[request.id.libraryRootPath, default: 0]
        let onScreenTransfer = isOnScreen(request)
        OtosLog.mediaIO.notice(
            """
            op=materialization.request phase=dispatched priority=\(request.priority.description, privacy: .public) \
            effectivePriority=\(entry.effectivePriority.description, privacy: .public) \
            rootPath=\(request.id.libraryRootPath.rawValue, privacy: .public) \
            relativePath=\(request.id.relativePath.rawValue, privacy: .public) \
            queueWaitMs=\(queueWaitMs, privacy: .public) inFlight=\(currentInFlight, privacy: .public) \
            inFlightBytes=\(currentBytes, privacy: .public) \
            sameRootBackground=\(sameRootBackground, privacy: .public) \
            onScreen=\(onScreenTransfer, privacy: .public)
            """
        )
    }

    /// The volume a download writes to and, for one that waits for the floor, its
    /// figure. Read off the actor: CacheDelete answers the figure over XPC and may be
    /// recalculating (ADR 0032 rule 6).
    @concurrent
    private static func floorReading(
        _ volumeCapacity: VolumeCapacityReader,
        for url: URL,
        readsCapacity: Bool
    ) async -> (volume: URL, reported: Int64?) {
        (FreeSpaceFloor.volume(of: url), readsCapacity ? volumeCapacity(url) : nil)
    }

    /// Admits a download against its volume's ledger and commits its bytes, applied
    /// synchronously after the read so no other admission interleaves. A download that
    /// does not wait for the floor is committed without the check. Returns `false` when
    /// the floor holds the download, or when it is no longer in flight.
    private func commitDownload(
        _ id: MediaAssetID,
        reading: (volume: URL, reported: Int64?),
        waitsForFloor: Bool
    ) -> Bool {
        guard var entry = inFlightByID[id] else {
            return false
        }
        let bytes = entry.request.sourceSize ?? 0
        var ledger = ledgers[reading.volume] ?? FreeSpaceLedger()
        if waitsForFloor {
            guard ledger.admit(bytes, reported: reading.reported) else {
                OtosLog.mediaIO.notice(
                    """
                    op=materialization.request phase=floorHeld priority=\(entry.request.priority.description, privacy: .public) \
                    rootPath=\(id.libraryRootPath.rawValue, privacy: .public) \
                    relativePath=\(id.relativePath.rawValue, privacy: .public) \
                    sourceSize=\(entry.request.sourceSize ?? -1, privacy: .public) \
                    inFlightBytes=\(ledger.inFlightBytes, privacy: .public) \
                    reported=\(reading.reported ?? -1, privacy: .public) \
                    available=\(ledger.available(reported: reading.reported) ?? -1, privacy: .public) \
                    floor=\(FreeSpaceFloor.bytes, privacy: .public)
                    """
                )
                return false
            }
        } else {
            ledger.commit(bytes)
        }
        ledgers[reading.volume] = ledger
        entry.floorCommit = (reading.volume, bytes)
        inFlightByID[id] = entry
        return true
    }

    /// Settles a download's commitment with the bytes its outcome landed (all of them when
    /// it downloaded the file, none when the file was already local or nothing arrived), and
    /// drops the volume's ledger once nothing committed is in flight there.
    private func settleCommitment(of entry: InFlightEntry, outcome: MaterializationOutcome) {
        guard let commit = entry.floorCommit else { return }
        ledgers[commit.volume]?.settle(committed: commit.bytes, landed: outcome.landedBytes(of: commit.bytes))
        if !inFlightByID.values.contains(where: { $0.floorCommit?.volume == commit.volume }) {
            ledgers[commit.volume] = nil
        }
    }

    private func finishOperation(
        _ id: MediaAssetID,
        result: MaterializationResult,
        providerFinishedAt: ContinuousClock.Instant
    ) {
        guard let entry = inFlightByID.removeValue(forKey: id) else {
            return
        }
        recordProviderBreakerOutcome(
            result.outcome,
            rootPath: id.libraryRootPath,
            effectivePriority: entry.effectivePriority
        )
        removeAccounting(for: entry)
        settleCommitment(of: entry, outcome: result.outcome)
        if entry.effectivePriority == .interactive {
            publishTransfers()
        }
        if result.isMaterialized {
            finishedInRun += 1
            finishedBytesInRun = entry.request.sourceSize.flatMap { size in finishedBytesInRun.map { $0 + size } }
        }
        if result.outcome == .materialized {
            ringLandings()
        }
        let deliveredAt = clock.now
        let providerMs = DiagnosticsTiming.milliseconds(from: entry.dispatchedAt, to: providerFinishedAt)
        let completionDeliveryMs = DiagnosticsTiming.milliseconds(from: providerFinishedAt, to: deliveredAt)
        for waiter in entry.waiters.values {
            waiter.continuation.resume(returning: result)
        }
        let totalMs = entry.waiters.values
            .map { DiagnosticsTiming.milliseconds(from: $0.requestedAt, to: deliveredAt) }
            .max() ?? providerMs
        let outcome = result.outcome.diagnosticDescription
        // A transfer its waiters gave up on (a Cancel in the hand-off bar) did not fail: it is
        // logged as cancelled, so a search for failed downloads finds only failures.
        let phase = result.isMaterialized ? "completed" : result.outcome == .cancelled ? "cancelled" : "failed"
        let currentInFlight = inFlightCount
        let currentBytes = inFlightBytes
        let onScreenTransfer = isOnScreen(entry.request)
        OtosLog.mediaIO.notice(
            """
            op=materialization.request phase=\(phase, privacy: .public) onScreen=\(onScreenTransfer, privacy: .public) \
            priority=\(entry.request.priority.description, privacy: .public) \
            effectivePriority=\(entry.effectivePriority.description, privacy: .public) \
            rootPath=\(id.libraryRootPath.rawValue, privacy: .public) \
            relativePath=\(id.relativePath.rawValue, privacy: .public) \
            providerMs=\(providerMs, privacy: .public) completionDeliveryMs=\(completionDeliveryMs, privacy: .public) \
            totalMs=\(totalMs, privacy: .public) outcome=\(outcome, privacy: .public) \
            rerequestCount=\(result.rerequestCount, privacy: .public) inFlight=\(currentInFlight, privacy: .public) \
            inFlightBytes=\(currentBytes, privacy: .public) \
            countedBytes=\(entry.meter.progress?.receivedBytes ?? -1, privacy: .public)
            """
        )
        wake()
    }

    private func removeAccounting(for entry: InFlightEntry) {
        inFlightCount -= 1
        inFlightBytes -= entry.estimatedBytes
        if entry.request.priority == .device {
            inFlightDeviceCount -= 1
        }
        if entry.effectivePriority == .interactive {
            effectiveInteractiveCount -= 1
        }
    }

    private func adjustEffectiveInteractive(from old: Priority, to new: Priority) {
        if old != .interactive, new == .interactive {
            effectiveInteractiveCount += 1
        } else if old == .interactive, new != .interactive {
            effectiveInteractiveCount -= 1
        }
    }

    // MARK: - Provider breaker (per-root, process-local)

    private func isBreakerOpen(for rootPath: LibraryRootPath) -> Bool {
        guard let until = breakerOpenUntilByRoot[rootPath] else {
            return false
        }
        if until > clock.now {
            return true
        }
        breakerOpenUntilByRoot[rootPath] = nil
        return false
    }

    private func recordProviderBreakerOutcome(
        _ outcome: MaterializationOutcome,
        rootPath: LibraryRootPath,
        effectivePriority: Priority
    ) {
        switch outcome {
        case .providerUnavailable:
            // Only background/device failures open the breaker. A user's own click
            // failing must never lengthen a suppression window.
            guard effectivePriority != .interactive else { return }
            let next = (providerUnavailableStreakByRoot[rootPath] ?? 0) + 1
            providerUnavailableStreakByRoot[rootPath] = next
            guard next >= breakerThreshold else {
                return
            }
            providerUnavailableStreakByRoot[rootPath] = 0
            let cooldown = breakerCooldown
            let until = clock.now.advanced(by: breakerCooldown)
            breakerOpenUntilByRoot[rootPath] = until
            OtosLog.mediaIO.notice(
                """
                op=materialization.providerBreaker phase=opened rootPath=\(rootPath.rawValue, privacy: .public) \
                streak=\(next, privacy: .public) cooldownMs=\(DiagnosticsTiming.milliseconds(cooldown), privacy: .public)
                """
            )
            scheduleBreakerWake()
        case .materialized, .alreadyMaterialized:
            // Any success closes it, including an interactive one — that is the
            // implicit retry path.
            let hadBreaker = breakerOpenUntilByRoot[rootPath] != nil
            let hadStreak = (providerUnavailableStreakByRoot[rootPath] ?? 0) > 0
            if hadBreaker || hadStreak {
                providerUnavailableStreakByRoot[rootPath] = nil
                breakerOpenUntilByRoot[rootPath] = nil
                OtosLog.mediaIO.notice(
                    "op=materialization.providerBreaker phase=closed rootPath=\(rootPath.rawValue, privacy: .public)"
                )
                wake()
            }
        case .requestFailed, .timedOut, .insufficientLocalSpace, .cancelled, .statusUnavailable,
             .deviceUnavailable, .serverUnreachable, .absentAtSource, .refusedReadOnly:
            // Inconclusive / slow / cancelled: neither opens nor closes the breaker.
            // `deviceUnavailable` and `serverUnreachable` belong here rather than with the
            // failures: an absent camera or a silent server says nothing about a
            // *provider's* health, and letting it open the breaker would suppress a root
            // for a reason unrelated to it.
            break
        }
    }

    private func scheduleBreakerWake() {
        guard !isShuttingDown else {
            return
        }
        guard let nextUntil = breakerOpenUntilByRoot.values.min() else {
            breakerWakeTask?.cancel()
            breakerWakeTask = nil
            activity.wake = nil
            return
        }
        breakerWakeTask?.cancel()
        activity.wake = OwnerWake(kind: .backoff, at: nextUntil)
        breakerWakeTask = Task { [weak self, clock, nextUntil] in
            do {
                // time: backoff — the per-root breaker after a provider stopped serving
                try await clock.sleep(until: nextUntil, tolerance: .milliseconds(250))
            } catch {
                return
            }
            await self?.handleBreakerCooldownFired()
        }
    }

    private func handleBreakerCooldownFired() {
        breakerWakeTask = nil
        // Expire any breaker whose window elapsed; keep future ones armed.
        let now = clock.now
        let expiredRoots = breakerOpenUntilByRoot.filter { $0.value <= now }.map(\.key)
        for root in expiredRoots {
            breakerOpenUntilByRoot[root] = nil
            OtosLog.mediaIO.notice(
                "op=materialization.providerBreaker phase=cooldownExpired rootPath=\(root.rawValue, privacy: .public)"
            )
        }
        scheduleBreakerWake()
        wake()
    }

    private func currentAdmissionSnapshot() -> MaterializationAdmissionPolicy.Snapshot {
        let largeVideos = inFlightByID.values.filter { policy.isLargeVideo($0.request) }
        let onScreenLargeVideos = largeVideos.count { isOnScreen($0.request) }
        return MaterializationAdmissionPolicy.Snapshot(
            count: inFlightCount,
            bytes: inFlightBytes,
            largeVideoCount: largeVideos.count - onScreenLargeVideos,
            deviceCount: inFlightDeviceCount,
            backgroundByRoot: backgroundByRoot,
            onScreenLargeVideoCount: onScreenLargeVideos
        )
    }

    private func recordAdmission(
        priority: Priority?,
        rejections: [MaterializationAdmissionPolicy.Rejection: Int],
        admitted: Int
    ) {
        let snapshot = AdmissionSnapshot(
            priority: priority,
            rejections: rejections,
            admitted: admitted,
            pendingInteractive: interactiveQueue.count,
            pendingCommand: commandQueue.count,
            pendingDevice: deviceQueue.count,
            pendingBackground: backgroundQueue.count,
            inFlight: inFlightCount,
            bytes: inFlightBytes,
            largeVideos: inFlightLargeVideos,
            effectiveInteractive: effectiveInteractiveCount,
            backgroundByRoot: backgroundByRoot
        )
        if admitted > 0 {
            let pendingInteractive = interactiveQueue.count
            let pendingCommand = commandQueue.count
            let pendingDevice = deviceQueue.count
            let pendingBackground = backgroundQueue.count
            let currentInFlight = inFlightCount
            let currentBytes = inFlightBytes
            OtosLog.mediaIO.notice(
                """
                op=materialization.admission phase=dispatched \
                priority=\(priority?.description ?? "none", privacy: .public) \
                admitted=\(admitted, privacy: .public) pendingInteractive=\(pendingInteractive, privacy: .public) \
                pendingCommand=\(pendingCommand, privacy: .public) pendingDevice=\(pendingDevice, privacy: .public) \
                pendingBackground=\(pendingBackground, privacy: .public) \
                inFlight=\(currentInFlight, privacy: .public) bytes=\(currentBytes, privacy: .public)
                """
            )
        }
        guard !rejections.isEmpty else {
            publishUnblockedIfNeeded()
            return
        }
        guard snapshot != lastBlockedSnapshot else {
            return
        }
        lastBlockedSnapshot = snapshot
        diagnosticSink?(snapshot)
        let pendingInteractive = interactiveQueue.count
        let pendingCommand = commandQueue.count
        let pendingDevice = deviceQueue.count
        let pendingBackground = backgroundQueue.count
        let currentInFlight = inFlightCount
        let currentBytes = inFlightBytes
        let currentInteractive = effectiveInteractiveCount
        for (reason, count) in rejections.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            OtosLog.mediaIO.notice(
                """
                op=materialization.admission phase=blocked \
                priority=\(priority?.description ?? "none", privacy: .public) \
                reason=\(reason.rawValue, privacy: .public) rejected=\(count, privacy: .public) \
                admitted=\(admitted, privacy: .public) pendingInteractive=\(pendingInteractive, privacy: .public) \
                pendingCommand=\(pendingCommand, privacy: .public) pendingDevice=\(pendingDevice, privacy: .public) \
                pendingBackground=\(pendingBackground, privacy: .public) \
                inFlight=\(currentInFlight, privacy: .public) bytes=\(currentBytes, privacy: .public) \
                effectiveInteractive=\(currentInteractive, privacy: .public)
                """
            )
        }
    }

    private func publishUnblockedIfNeeded() {
        guard lastBlockedSnapshot != nil else {
            return
        }
        lastBlockedSnapshot = nil
        diagnosticSink?(nil)
        OtosLog.mediaIO.notice("op=materialization.admission phase=unblocked")
    }

    private func wake() {
        guard !isShuttingDown else {
            return
        }
        activity.request()
        wakeContinuation.yield()
    }

    private func queue(for priority: Priority) -> [MediaAssetID] {
        switch priority {
        case .interactive: interactiveQueue
        case .command: commandQueue
        case .device: deviceQueue
        case .background: backgroundQueue
        }
    }

    private func appendToQueue(_ id: MediaAssetID, priority: Priority) {
        switch priority {
        case .interactive: interactiveQueue.append(id)
        case .command: commandQueue.append(id)
        case .device: deviceQueue.append(id)
        case .background: backgroundQueue.append(id)
        }
    }

    private func removeFromQueue(_ id: MediaAssetID, priority: Priority) {
        switch priority {
        case .interactive: interactiveQueue.removeAll { $0 == id }
        case .command: commandQueue.removeAll { $0 == id }
        case .device: deviceQueue.removeAll { $0 == id }
        case .background: backgroundQueue.removeAll { $0 == id }
        }
    }

    private func maximumPriority(
        in waiters: [UInt64: Waiter],
        fallback: Priority = .background
    ) -> Priority {
        waiters.values.map(\.priority).max() ?? fallback
    }

    private func logLifecycle(
        phase: String,
        request: Request,
        effectivePriority: Priority,
        isNotice: Bool
    ) {
        let fields = [
            "priority": request.priority.description,
            "effectivePriority": effectivePriority.description,
            "rootPath": request.id.libraryRootPath.rawValue,
            "relativePath": request.id.relativePath.rawValue,
        ]
        if isNotice {
            OtosLog.mediaIO.noticeOperation("materialization.request", phase: phase, fields: fields)
        } else {
            OtosLog.mediaIO.debugOperation("materialization.request", phase: phase, fields: fields)
        }
    }
}

private extension MaterializationCoordinator.Priority {
    nonisolated var description: String {
        switch self {
        case .interactive: "interactive"
        case .command: "command"
        case .device: "device"
        case .background: "background"
        }
    }
}

extension MaterializationResult {
    nonisolated static var cancelled: MaterializationResult {
        MaterializationResult(outcome: .cancelled, rerequestCount: 0, elapsedMs: 0)
    }
}

/// Closure adapter for focused tests: in-place files only, with an injectable status so a
/// test can stand in for a dataless placeholder. It tracks no requests of its own.
nonisolated struct ClosureMaterializationRequester: MaterializationRequesting {
    let status: @Sendable (URL) -> FileMaterializationStatus
    let operation: @Sendable (URL) async -> MaterializationResult

    init(
        status: @escaping @Sendable (URL) -> FileMaterializationStatus = FileMaterialization.status(of:),
        operation: @escaping @Sendable (URL) async -> MaterializationResult
    ) {
        self.status = status
        self.operation = operation
    }

    func materialize(_ request: MaterializationCoordinator.Request) async -> MaterializationResult {
        await operation(request.id.fileURL)
    }

    func locality(of id: MediaAssetID) async -> OriginalLocality {
        .inPlace(status(id.fileURL))
    }
}
