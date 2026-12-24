import Foundation
import OSLog
import Synchronization

/// RAW version reconciler guide (ADR 0089, ADR 0091)
///
/// Makes each RAW's files match what the person wished for them: converts the RAW, and lets go
/// of the versions of its photo that are not kept. The wish is durable, a row per RAW in the
/// Store (`raw_version_wish`), written by an import as each RAW's copy settles or by Manage RAW
/// Versions…, and kept until the files match it, through a pause, a quit or a crash. The files
/// are the truth: a conversion is known by the mark in its file, and a photo whose files already
/// match is decided with nothing to do, so reconciling a wish again never repeats work.
///
/// Per photo, in this order, so a stop at any point loses nothing:
/// 1. read the shot as the catalog holds it now;
/// 2. when a conversion is due, bring the RAW's bytes here, develop it with its edit (Auto's when
///    Settings applies it and there is none) and write the still in a scratch folder, with no
///    lease held; then, under the library's namespace lease, publish it beside the RAW, never
///    over another file, read it back, and write its row;
/// 3. while the import that wished it still copies, stop there: the shot's other files may be
///    on their way. Once its copies are done (`raw_version_import` ends), go on;
/// 4. hide what is not kept behind the wish's Move to Trash and end the wish, in one
///    transaction; `MediaTrashCoordinator` moves the files, and its undo brings them back;
/// 5. when the RAW stays and Otos downloaded it for this, take its bytes off this Mac again
///    (ADR 0096), so a library larger than the disk is converted a few RAWs at a time.
///
/// Up to `inFlight` photos are worked on at once: the render lane develops one RAW at a time, so
/// the others bring their bytes here and read their Auto meanwhile. A RAW is wished for as its
/// copy lands, so it is usually converted while its bytes are still on this Mac.
///
/// A photo that cannot be converted keeps every version it has: its wish ends and it is counted
/// in the outcome. Nothing is retried behind the person's back. A full disk is no photo's fault:
/// it pauses the queue, every wish kept, until Resume.
///
/// Pause keeps every wish and works on none until Resume: a photo being developed finds its wish
/// paused before it is published and is left as it was.
actor RawVersionCoordinator {
    /// Why a photo kept every version it has.
    nonisolated enum Failure: String, Error, Equatable, Sendable {
        case unavailable
        case undecodable
        case outOfSpace
        case notWritten
    }

    /// What one import or command came to, once every photo it wished for is decided.
    nonisolated struct Outcome: Equatable, Sendable {
        let trashBatch: MediaTrashBatchID
        let importBatch: ImportBatchID?
        var converted = 0
        /// Files on their way to the Trash.
        var trashed: [MediaAssetID] = []
        /// The person's choices those files left on the version kept, which a redo leaves again.
        var carries: [DuplicateCarry] = []
        var failures: [MediaAssetID: Failure] = [:]
    }

    /// The photos worked on since the queue was last empty: `finished` of `total` that are not
    /// paused, and how many more wait paused.
    nonisolated struct Progress: Equatable, Sendable {
        var finished: Int
        var total: Int
        var paused = 0
        /// Paused by Otos, since the disk had no room for the next conversion.
        var pausedForSpace = false
    }

    nonisolated enum Event: Equatable, Sendable {
        /// The progress of the photos wished for; nil when none is, or when none of them is to be
        /// converted, which leaves only the Trash's own progress.
        case progress(Progress?)
        /// The RAWs whose wishes ask for a conversion not yet made, paused ones and the one being
        /// developed included: what the tiles mark as waiting (APP-119). Empty once none is.
        case waiting(Set<MediaAssetID>)
        /// Files hidden behind `batch`, for the window that keeps its undo.
        case letGo(batch: MediaTrashBatchID, ids: [MediaAssetID])
        case finished(Outcome)
    }

    /// Draws the RAW and writes it as a still: the boundary a test makes fail or replaces, since
    /// no RAW may be checked in.
    typealias Converter = @Sendable (_ raw: URL, _ recipe: EditRecipe, _ format: RAWHandOffFormat, _ to: URL) async throws -> Void
    /// Gives a RAW's stored preview what only its original can, before the original leaves.
    typealias PreviewRefresher = @Sendable (_ raw: MediaAssetID) async -> Void
    /// `MaterializationCoordinator.evict`.
    typealias Evictor = @Sendable (DownloadedOriginal) async -> EvictionOutcome
    typealias AutoReader = @Sendable (_ raw: URL) async throws -> EditRecipe?

    /// Photos worked on at once: one developing on the render lane, which takes one RAW at a
    /// time, while the others bring their bytes and read their Auto.
    static let inFlight = 3

    private let store: CatalogStore
    private let materialization: any MaterializationRequesting
    private let volumeCapacity: VolumeCapacityReader
    private let convert: Converter
    private let readAuto: AutoReader
    private let refreshPreview: PreviewRefresher
    private let evict: Evictor
    private let trashKick: @Sendable () -> Void
    /// Told while RAWs are converted, so no description starts beside their develops (ADR 0057).
    private let room: BackgroundRoom

    nonisolated let events: AsyncStream<Event>
    private let eventContinuation: AsyncStream<Event>.Continuation
    private let wakeStream: AsyncStream<Void>
    private let wakeContinuation: AsyncStream<Void>.Continuation
    private var drainTask: Task<Void, Never>?
    private var isShuttingDown = false
    private var outcomes: [MediaTrashBatchID: Outcome] = [:]
    private var finishedInRun = 0
    /// The waiting RAWs last reported (`Event.waiting`).
    private var published: Set<MediaAssetID> = []
    /// The progress last reported.
    private var publishedProgress: Progress??
    /// RAWs worked on as far as they go while their import still copies: left until its copies
    /// are done.
    private var parked: Set<MediaAssetID> = []
    /// The conversions made for parked RAWs, which their photo's decision counts as made for it.
    private var madeWhileCopying: [MediaAssetID: MediaAssetID] = [:]
    /// Wishes paused, as last read.
    private var pausedNow = 0
    /// Whether the pause is Otos's own, for want of room.
    private var pausedForSpace = false
    /// RAWs whose bytes were in the cloud alone until a conversion had them downloaded, by what
    /// they were once here: each leaves again when its photo is decided. Kept only in memory: what
    /// a quit leaves behind is macOS's to evict, as any download is (ADR 0008).
    private var downloaded: [MediaAssetID: OriginalFileState] = [:]
    /// Those whose photo is decided.
    private var leaving: Set<MediaAssetID> = []

    init(
        store: CatalogStore,
        materialization: any MaterializationRequesting,
        volumeCapacity: @escaping VolumeCapacityReader,
        convert: @escaping Converter = RawVersionCoordinator.developAndWrite,
        readAuto: @escaping AutoReader = { try await LiveEditRenderer.defaultAuto.defaultAutoReading($0).recipe },
        refreshPreview: @escaping PreviewRefresher,
        evict: @escaping Evictor,
        room: BackgroundRoom = BackgroundRoom(),
        trashKick: @escaping @Sendable () -> Void
    ) {
        self.store = store
        self.materialization = materialization
        self.volumeCapacity = volumeCapacity
        self.convert = convert
        self.readAuto = readAuto
        self.refreshPreview = refreshPreview
        self.evict = evict
        self.trashKick = trashKick
        self.room = room
        (events, eventContinuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .unbounded)
        (wakeStream, wakeContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: - Lifecycle

    func start() {
        guard drainTask == nil, !isShuttingDown else { return }
        let wakes = wakeStream
        wakeContinuation.yield()
        drainTask = Task { [weak self] in
            for await _ in wakes {
                guard let self else { return }
                await drain()
            }
        }
    }

    func shutdown() async {
        isShuttingDown = true
        wakeContinuation.finish()
        drainTask?.cancel()
        // The drain may wait for a root another owner holds, which only a release would end.
        await store.wakeNamespaceLeaseWaiters()
        await drainTask?.value
        eventContinuation.finish()
    }

    /// Wishes were written, an import's copies are done, or a pause ended. Coalesced.
    nonisolated func kick() {
        wakeContinuation.yield()
    }

    /// Keeps every wish and works on none: the status bar's Pause.
    func pause() async {
        do {
            try await store.setRawVersionsPaused(true)
            pausedForSpace = false
        } catch {
            log("pauseFailed", error)
        }
        kick()
    }

    /// The status bar's Resume.
    func resume() async {
        do {
            try await store.setRawVersionsPaused(false)
            pausedForSpace = false
        } catch {
            log("resumeFailed", error)
        }
        kick()
    }

    // MARK: - Reconciling

    private func drain() async {
        // Told for the queue, not RAW by RAW: a description started between two would run beside
        // the next one's develop.
        defer { room.update { $0.convertsRAWs = false } }
        while !isShuttingDown {
            let wishes: [RawVersionWish]
            do {
                wishes = try await store.backgroundReads.rawVersionWishes()
            } catch {
                // Not an empty queue: the wishes stand, and the next wake reads them again.
                log("readFailed", error)
                return
            }
            let runnable = settle(wishes)
            guard !runnable.isEmpty else { return }
            room.update { $0.convertsRAWs = runnable.contains { $0.choice.converts != nil } }
            guard await work(on: runnable) else { return }
        }
    }

    /// Brings what this queue holds in step with `wishes` as the catalog holds them now, says
    /// so, and returns the wishes to work on.
    private func settle(_ wishes: [RawVersionWish]) -> [RawVersionWish] {
        let byRaw = Dictionary(wishes.map { ($0.raw, $0) }, uniquingKeysWith: { $1 })
        // A parked photo goes on once its import's copies are done, or its wish is gone.
        parked = parked.filter { byRaw[$0]?.importCopying == true }
        madeWhileCopying = madeWhileCopying.filter { byRaw[$0.key] != nil }
        finishOutcomes(besides: Set(wishes.map(\.trashBatch)))
        let waiting = Set(wishes.filter { $0.choice.converts != nil && !parked.contains($0.raw) }.map(\.raw))
        if waiting != published {
            published = waiting
            eventContinuation.yield(.waiting(waiting))
        }
        let runnable = wishes.filter { !$0.paused && !parked.contains($0.raw) }
        pausedNow = wishes.count(where: \.paused)
        if runnable.isEmpty, parked.isEmpty, pausedNow == 0 {
            finishedInRun = 0
        }
        report(wishes.contains { $0.choice.converts != nil } || finishedInRun > 0
            ? progress(open: runnable.count)
            : nil)
        return runnable
    }

    private func progress(open: Int) -> Progress {
        Progress(
            finished: finishedInRun, total: finishedInRun + open, paused: pausedNow,
            pausedForSpace: pausedForSpace && pausedNow > 0
        )
    }

    private func report(_ progress: Progress?) {
        let shown = progress.flatMap { $0.total == 0 && $0.paused == 0 ? nil : $0 }
        guard publishedProgress != .some(shown) else { return }
        publishedProgress = .some(shown)
        eventContinuation.yield(.progress(shown))
    }

    /// Works on `wishes`, `inFlight` at a time, in their order. False when the catalog could not
    /// take a decision: the wishes wait for the next wake or launch.
    private func work(on wishes: [RawVersionWish]) async -> Bool {
        await withTaskGroup(of: Decision.self, returning: Bool.self) { group in
            var queue = wishes[...]
            var running = 0
            var blocked = false
            while running < Self.inFlight, let next = queue.popFirst() {
                group.addTask { await self.decide(next) }
                running += 1
            }
            for await decision in group {
                running -= 1
                switch decision {
                case .decided, .parked:
                    finishedInRun += 1
                    report(progress(open: running + queue.count))
                case .again:
                    break
                case .blocked:
                    blocked = true
                }
                guard !blocked, !isShuttingDown else { continue }
                if let next = queue.popFirst() {
                    group.addTask { await self.decide(next) }
                    running += 1
                }
            }
            return !blocked
        }
    }

    private enum Decision: Sendable {
        case decided
        /// Converted, or nothing to convert, while its import still copies: what is not kept
        /// waits for the copies to be done.
        case parked
        /// The photo changed or its wish was paused or replaced while it was worked on: it is
        /// read again.
        case again
        /// The catalog could not take the decision: the wish waits for the next wake or launch.
        case blocked
    }

    private struct ShotChanged: Error {}

    /// Reports each command none of whose photos is still wished for.
    private func finishOutcomes(besides open: Set<MediaTrashBatchID>) {
        for (batch, outcome) in outcomes where !open.contains(batch) {
            outcomes[batch] = nil
            OtosLog.mediaIO.noticeOperation("rawVersions.queue", phase: "finish", fields: [
                "trashBatch": "\(batch.unixMilliseconds)",
                "importBatch": outcome.importBatch.map { "\($0.unixMilliseconds)" } ?? "none",
                "converted": "\(outcome.converted)", "trashed": "\(outcome.trashed.count)",
                "failed": "\(outcome.failures.count)",
                "reasons": Set(outcome.failures.values.map(\.rawValue)).sorted().joined(separator: ","),
            ])
            eventContinuation.yield(.finished(outcome))
        }
    }

    private func decide(_ wish: RawVersionWish) async -> Decision {
        do {
            var failure: Failure?
            var converted = false
            var hidden: [MediaAssetID] = []
            var carries: [DuplicateCarry] = []
            switch try await store.backgroundReads.rawShot(for: wish) {
            case let .shot(shot):
                do {
                    let made = try await conversionDue(for: shot, wish)
                    converted = made != nil
                    if wish.importCopying {
                        parked.insert(wish.raw)
                        if let made {
                            madeWhileCopying[wish.raw] = made
                        }
                        record(wish, converted: converted)
                        OtosLog.mediaIO.noticeOperation("rawVersions.queue", phase: "parked", fields: [
                            "id": wish.raw.relativePath.rawValue, "converted": "\(converted)",
                        ])
                        return .parked
                    }
                    // A conversion made while its import copied counts for the photo it was made for.
                    let conversion = made ?? madeWhileCopying.removeValue(forKey: wish.raw)
                    let letGo = RawVersionPolicy.letGo(shot, wish.choice, converted: conversion)
                    let kept = RawVersionPolicy.kept(shot, lettingGo: letGo, converted: conversion)
                    if !letGo.isEmpty, kept.map(Self.isInLibrary) != true {
                        throw Failure.unavailable
                    }
                    hidden = try await store.settleRawVersions(wish, lettingGo: letGo, keeping: kept)
                    if let kept {
                        carries = hidden.map { DuplicateCarry(from: $0, to: kept, work: .choice) }
                    }
                } catch Failure.outOfSpace {
                    return await pauseForSpace(wish)
                } catch let caught as Failure {
                    failure = caught
                    _ = try await store.settleRawVersions(wish, lettingGo: [], keeping: nil)
                }
            case .none:
                // Gone since it was wished for, or two RAWs of its folder share its name.
                OtosLog.mediaIO.noticeOperation("rawVersions.queue", phase: "noShot", fields: [
                    "id": wish.raw.relativePath.rawValue,
                ])
                _ = try await store.settleRawVersions(wish, lettingGo: [], keeping: nil)
            case .withdrawn:
                return .again
            }
            record(wish, converted: converted, failure: failure, hidden: hidden, carries: carries)
            if !hidden.isEmpty {
                eventContinuation.yield(.letGo(batch: wish.trashBatch, ids: hidden))
                trashKick()
            }
            if hidden.contains(wish.raw) {
                // On its way to the Trash, which takes only a file whose bytes are here.
                downloaded[wish.raw] = nil
            } else if downloaded[wish.raw] != nil {
                leaving.insert(wish.raw)
            }
            await evictDownloads()
            return .decided
        } catch is ShotChanged {
            return .again
        } catch is CancellationError {
            // Paused or replaced while it was developed, or the queue is ending.
            return isShuttingDown ? .blocked : .again
        } catch {
            log("decideFailed", error, wish.raw)
            return .blocked
        }
    }

    /// Adds what was done for `wish` to its command's outcome.
    private func record(
        _ wish: RawVersionWish, converted: Bool, failure: Failure? = nil,
        hidden: [MediaAssetID] = [], carries: [DuplicateCarry] = []
    ) {
        var outcome = outcomes[wish.trashBatch] ?? Outcome(trashBatch: wish.trashBatch, importBatch: wish.importBatch)
        outcome.converted += converted ? 1 : 0
        outcome.failures[wish.raw] = failure
        outcome.trashed += hidden
        outcome.carries += carries
        outcomes[wish.trashBatch] = outcome
    }

    /// The disk has no room for a conversion: every wish is kept and none worked on until the
    /// person makes room and resumes.
    private func pauseForSpace(_ wish: RawVersionWish) async -> Decision {
        do {
            pausedForSpace = true
            try await store.setRawVersionsPaused(true)
            log("pausedForSpace", Failure.outOfSpace, wish.raw)
            return .again
        } catch {
            pausedForSpace = false
            log("pauseFailed", error, wish.raw)
            return .blocked
        }
    }

    // MARK: - Taking downloads off this Mac again

    /// Evicts each RAW a conversion had downloaded once its photo is decided. One still busy is
    /// asked for again after the next photo. One that owes enrichment work stays, since
    /// enrichment would only download it again.
    private func evictDownloads() async {
        for raw in leaving {
            // Taken out before the first await: another photo's decision may be here too.
            guard leaving.remove(raw) != nil, let state = downloaded[raw] else { continue }
            do {
                guard try await store.backgroundReads.hasEveryProduct(raw) else {
                    downloaded[raw] = nil
                    OtosLog.mediaIO.noticeOperation("original.evict", phase: "owesEnrichment", fields: [
                        "id": raw.relativePath.rawValue,
                    ])
                    continue
                }
            } catch {
                log("evictReadFailed", error, raw)
                leaving.insert(raw)
                continue
            }
            await refreshPreview(raw)
            if await evict(DownloadedOriginal(id: raw, state: state)) == .busy {
                leaving.insert(raw)
            } else {
                downloaded[raw] = nil
            }
        }
    }

    // MARK: - Converting

    /// The conversion `wish` asks for, made and catalogued; nil when none is due.
    private func conversionDue(
        for shot: RawShot, _ wish: RawVersionWish
    ) async throws -> MediaAssetID? {
        guard let format = wish.choice.converts, RawVersionPolicy.converts(shot, wish.choice) else { return nil }
        let start = ContinuousClock.now
        let raw = shot.raw
        let root = raw.libraryRootPath.url
        let wasInCloud = await materialization.locality(of: raw) == .fetchable
        let download = wasInCloud ? FileMaterialization.fileState(of: raw.fileURL)?.size ?? 0 : 0
        guard FreeSpaceFloor.admits(Self.largestConversion + download, available: volumeCapacity(root)) else {
            throw Failure.outOfSpace
        }
        guard await materialization.ensureLocal(.init(id: raw, sourceSize: nil, isVideo: false, priority: .command)).isLocal,
              FileMaterialization.status(of: raw.fileURL) == .materialized
        else {
            throw Failure.unavailable
        }
        if wasInCloud {
            downloaded[raw] = FileMaterialization.fileState(of: raw.fileURL)
        }
        let local = ContinuousClock.now
        let recipe = try await recipe(for: raw)
        let scratch: URL
        do {
            scratch = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: root, create: true
            )
        } catch {
            log("scratchFailed", error, raw)
            throw Failure.notWritten
        }
        defer { Self.removeOwn(scratch) }
        let staged = scratch.appending(path: "conversion.\(format.fileExtension)")
        let developStart = ContinuousClock.now
        do {
            try await convert(raw.fileURL, recipe, format, staged)
            try Self.copyDates(from: raw.fileURL, to: staged)
        } catch let error as CancellationError {
            throw error
        } catch is ImageRenderer.RenderError {
            log("undecodable", Failure.undecodable, raw)
            throw Failure.undecodable
        } catch {
            log("writeFailed", error, raw)
            throw MediaFileWriter.refusedForSpace(error) ? Failure.outOfSpace : Failure.notWritten
        }
        let developed = ContinuousClock.now
        guard case let .acquired(lease) = await store.acquireNamespaceMutationLease(for: raw.libraryRootPath, owner: .rawConversion) else {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
        let result: Result<MediaAssetID, any Error>
        do {
            // Its library may have been renamed or reorganized, or the person may have paused or
            // replaced the wish, while this photo was developed. Its import may have brought the
            // camera's file since, which the conversion does not depend on.
            let current = try await store.backgroundReads.rawShot(for: wish)
            guard current != .withdrawn else { throw CancellationError() }
            guard case let .shot(now) = current, now.raw == shot.raw, now.conversions == shot.conversions,
                  now.editedSinceConversion == shot.editedSinceConversion
            else {
                throw ShotChanged()
            }
            result = try await .success(publish(staged, of: now, format: format, recipe: recipe, under: lease))
        } catch {
            result = .failure(error)
        }
        _ = await store.releaseNamespaceMutationLease(lease)
        let conversion = try result.get()
        OtosLog.mediaIO.noticeOperation("rawVersions.convert", phase: "finish", fields: [
            "id": raw.relativePath.rawValue, "name": conversion.relativePath.fileName,
            "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
            // Where the time went: bringing the RAW here, reading its Auto, developing and
            // writing it (its wait for the lane included, which its `render.still` line splits
            // out), and publishing under the lease.
            "localMs": "\(DiagnosticsTiming.milliseconds(from: start, to: local))",
            "recipeMs": "\(DiagnosticsTiming.milliseconds(from: local, to: developStart))",
            "developMs": "\(DiagnosticsTiming.milliseconds(from: developStart, to: developed))",
            "publishMs": "\(DiagnosticsTiming.milliseconds(since: developed))",
        ])
        return conversion
    }

    /// The RAW's own edit as a rendering of it is drawn with now, as enrichment decides it
    /// (ADR 0075). Its framing is left out: a conversion holds the whole frame and takes its
    /// photo's framing as the RAW does (ADR 0095), so the crop can still be changed on either.
    private func recipe(for raw: MediaAssetID) async throws -> EditRecipe {
        let edit = try await store.backgroundReads.renderingEdit(for: raw)
        guard edit.appliesAuto(to: raw.fileURL) else { return edit.recipe.unframed }
        // Vivid's values are the same for every RAW (ADR 0088).
        guard edit.defaultAuto.raw != .vivid else { return EditRecipe.neutral.vivid }
        do {
            return try await (readAuto(raw.fileURL) ?? edit.recipe).unframed
        } catch {
            log("autoFailed", error, raw)
            throw Failure.undecodable
        }
    }

    /// Puts the file beside its RAW under the first free name, reads it back and catalogues it.
    /// A file that does not read back as the conversion, or that the catalog refuses, is taken
    /// away again: it is this queue's own, published a moment ago under a name that was free.
    private func publish(
        _ staged: URL, of shot: RawShot, format: RAWHandOffFormat, recipe: EditRecipe, under lease: RootNamespaceMutationLease
    ) async throws -> MediaAssetID {
        let raw = shot.raw
        let folder = raw.fileURL.deletingLastPathComponent()
        let stem = raw.fileURL.deletingPathExtension().lastPathComponent
        for attempt in 1 ..< 1000 {
            let target = folder.appending(path: "\(RawConversionName.stem(ofRaw: stem, attempt: attempt)).\(format.fileExtension)")
            switch ExclusivePublication.publish(staging: staged, final: target) {
            case .destinationExists:
                continue
            case let .failed(failure):
                OtosLog.mediaIO.errorOperation("rawVersions.convert", phase: "publishFailed", fields: [
                    "id": raw.relativePath.rawValue, "detail": failure.detail,
                ])
                throw failure.outOfSpace ? Failure.outOfSpace : Failure.notWritten
            case .published:
                do {
                    guard let metadata = await MediaEnricher.localMetadata(target), metadata.metadata.isRawConversion == true,
                          let file = try CatalogScannedFileReader.scannedFile(fileURL: target, rootPath: raw.libraryRootPath)
                    else {
                        throw Failure.notWritten
                    }
                    try await store.landRawConversion(
                        LandedRawConversion(shot: shot, file: file, metadata: metadata, recipe: recipe), under: lease
                    )
                    return MediaAssetID(libraryRootPath: raw.libraryRootPath, relativePath: file.relativePath)
                } catch {
                    log("landFailed", error, raw)
                    Self.removeOwn(target)
                    throw Failure.notWritten
                }
            }
        }
        throw Failure.notWritten
    }

    /// Develops the RAW at full size and writes it as a hand-off does (ADR 0037), marked as a
    /// conversion.
    static func developAndWrite(_ raw: URL, _ recipe: EditRecipe, _ format: RAWHandOffFormat, _ target: URL) async throws {
        let rendered = try await ImageRenderer.background.render(raw, longEdge: nil, recipe: recipe, forCommand: true)
        try Task.checkCancellation()
        try await MediaFileWriter.writeImage(
            rendered.image, gain: rendered.hdr.kept(), as: format.type, quality: 0.92, metadataOf: raw,
            removingLocation: false, isRawConversion: true, to: target
        )
    }

    /// Room asked for before a conversion: above what a full-size still of any camera takes.
    /// The write's own refusal is the backstop.
    private static let largestConversion: Int64 = 100_000_000

    private static func isInLibrary(_ id: MediaAssetID) -> Bool {
        FileManager.default.fileExists(atPath: id.fileURL.path(percentEncoded: false))
    }

    /// A conversion was taken when its RAW was, and shows the RAW's file dates.
    private static func copyDates(from raw: URL, to url: URL) throws {
        let values = try raw.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        var dates = URLResourceValues()
        dates.creationDate = values.creationDate
        dates.contentModificationDate = values.contentModificationDate
        var url = url
        try url.setResourceValues(dates)
    }

    private static func removeOwn(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            OtosLog.mediaIO.errorOperation("rawVersions.convert", phase: "removeFailed", fields: [
                "name": url.lastPathComponent, "error": String(describing: error),
            ])
        }
    }

    private nonisolated func log(_ phase: String, _ error: any Error, _ id: MediaAssetID? = nil) {
        OtosLog.mediaIO.errorOperation("rawVersions.queue", phase: phase, fields: [
            "id": id?.relativePath.rawValue ?? "none", "error": String(describing: error),
        ])
    }
}
