import Foundation
import OSLog
import Synchronization

/// RAW version queue guide (ADR 0089)
///
/// Converts RAWs and lets go of the versions of a photo that are not kept. What to do is
/// durable: a row per RAW in the Store (`raw_version_request`), written by an import once its
/// copies have settled or by Manage RAW Versions…, and drained here one photo at a time.
/// `start()` resumes what an earlier run left.
///
/// Per photo, in this order, so a stop at any point loses nothing:
/// 1. read the shot as the catalog holds it now;
/// 2. bring the RAW's bytes here, develop it with its edit (Auto's when Settings applies it and
///    there is none) and write the still in a scratch folder: no lease held;
/// 3. under the library's namespace lease, publish it beside the RAW, never over another file,
///    read it back, and write its row;
/// 4. hide what is not kept behind the request's Move to Trash and drop the request, in one
///    transaction; `MediaTrashCoordinator` moves the files, and its undo brings them back.
///
/// A photo that cannot be converted keeps every version it has: its request is dropped and it is
/// counted in the outcome. Nothing is retried behind the user's back.
///
/// A cancel withdraws the requests: a photo already past its publication is finished, and one
/// being developed finds its request gone before it is published and is left as it was.
actor RawVersionCoordinator {
    /// Why a photo kept every version it has.
    nonisolated enum Failure: String, Error, Equatable, Sendable {
        case unavailable
        case undecodable
        case outOfSpace
        case notWritten
    }

    /// What one import or command came to, once every photo it asked for is decided.
    nonisolated struct Outcome: Equatable, Sendable {
        let trashBatch: MediaTrashBatchID
        let importBatch: ImportBatchID?
        var converted = 0
        /// Files on their way to the Trash.
        var trashed: [MediaAssetID] = []
        /// The person's choices those files left on the version kept, which a redo leaves again.
        var carries: [DuplicateCarry] = []
        var failures: [MediaAssetID: Failure] = [:]
        /// Cancelled, or ended by the app quitting: photos not reached keep every version.
        var stopped = false
    }

    nonisolated struct Progress: Equatable, Sendable {
        var finished: Int
        var total: Int
    }

    nonisolated enum Event: Equatable, Sendable {
        /// Photos decided of those asked for since the queue was last empty; nil when it is, or
        /// when none of them is to be converted, which leaves only the Trash's own progress.
        case progress(Progress?)
        /// The RAWs whose requests ask for a conversion not yet made, the one being developed
        /// included: what the tiles mark as waiting (APP-119). Empty once none is.
        case waiting(Set<MediaAssetID>)
        /// Files hidden behind `batch`, for the window that keeps its undo.
        case letGo(batch: MediaTrashBatchID, ids: [MediaAssetID])
        case finished(Outcome)
    }

    /// Draws the RAW and writes it as a still: the boundary a test makes fail or replaces, since
    /// no RAW may be checked in.
    typealias Converter = @Sendable (_ raw: URL, _ recipe: EditRecipe, _ format: RAWHandOffFormat, _ to: URL) async throws -> Void
    typealias AutoReader = @Sendable (_ raw: URL) async throws -> EditRecipe?

    private let store: CatalogStore
    private let materialization: any MaterializationRequesting
    private let volumeCapacity: VolumeCapacityReader
    private let convert: Converter
    private let readAuto: AutoReader
    private let trashKick: @Sendable () -> Void

    nonisolated let events: AsyncStream<Event>
    private let eventContinuation: AsyncStream<Event>.Continuation
    private let wakeStream: AsyncStream<Void>
    private let wakeContinuation: AsyncStream<Void>.Continuation
    private var drainTask: Task<Void, Never>?
    private var isShuttingDown = false
    /// Imports begun before this were an earlier run's.
    private let launch = ImportBatchID()
    /// Imports whose copies have settled and whose requests are not yet written.
    private nonisolated let copied = Mutex<[ImportBatchID]>([])
    private var outcomes: [MediaTrashBatchID: Outcome] = [:]
    private var finishedInRun = 0
    /// The waiting RAWs last reported (`Event.waiting`).
    private var published: Set<MediaAssetID> = []
    private var importWaiters: [ImportBatchID: [CheckedContinuation<Outcome?, Never>]] = [:]
    /// Imports whose requests are written and not all decided.
    private var requestedImports: Set<ImportBatchID> = []
    /// Imports cancelled before their requests were written.
    private var cancelledImports: Set<ImportBatchID> = []

    init(
        store: CatalogStore,
        materialization: any MaterializationRequesting,
        volumeCapacity: @escaping VolumeCapacityReader,
        convert: @escaping Converter = RawVersionCoordinator.developAndWrite,
        readAuto: @escaping AutoReader = { try await LiveEditRenderer.defaultAuto.defaultAutoReading($0).recipe },
        trashKick: @escaping @Sendable () -> Void
    ) {
        self.store = store
        self.materialization = materialization
        self.volumeCapacity = volumeCapacity
        self.convert = convert
        self.readAuto = readAuto
        self.trashKick = trashKick
        (events, eventContinuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .unbounded)
        (wakeStream, wakeContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: - Lifecycle

    func start() {
        guard drainTask == nil, !isShuttingDown else { return }
        let wakes = wakeStream
        wakeContinuation.yield()
        drainTask = Task { [weak self] in
            await self?.resumeInterruptedImports()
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
        releaseImportWaiters()
        eventContinuation.finish()
    }

    /// New requests exist. Coalesced.
    nonisolated func kick() {
        wakeContinuation.yield()
    }

    /// The copies of `batch` have settled: what it asked for its RAWs can begin.
    nonisolated func importCopied(_ batch: ImportBatchID) {
        copied.withLock { $0.append(batch) }
        kick()
    }

    /// Leaves every photo not yet decided as it is: those `importBatch` asked for, or all.
    func cancel(_ importBatch: ImportBatchID? = nil) async {
        if let importBatch, !requestedImports.contains(importBatch) {
            cancelledImports.insert(importBatch)
        }
        do {
            let withdrawn = try await store.withdrawRawVersions(importBatch)
            for (trashBatch, batch) in withdrawn {
                outcomes[trashBatch, default: Outcome(trashBatch: trashBatch, importBatch: batch)].stopped = true
            }
            OtosLog.mediaIO.noticeOperation("rawVersions.queue", phase: "cancelled", fields: ["commands": "\(withdrawn.count)"])
        } catch {
            log("cancelFailed", error)
        }
        kick()
    }

    /// What an import's versions came to, once every one of its photos is decided: what erasing
    /// its card waits for. Nil when that could not be known (the app is quitting, or the catalog
    /// could not take the requests), which proves nothing about any photo.
    func settleImport(_ batch: ImportBatchID) async -> Outcome? {
        guard !isShuttingDown else { return nil }
        return await withCheckedContinuation { continuation in
            importWaiters[batch, default: []].append(continuation)
            importCopied(batch)
        }
    }

    // MARK: - Draining

    private func resumeInterruptedImports() async {
        do {
            _ = try await store.requestInterruptedRawVersions(before: launch)
        } catch {
            log("resumeFailed", error)
        }
    }

    private func requestCopiedImports() async {
        for batch in copied.withLock({ batches in
            defer { batches = [] }
            return batches
        }) {
            do {
                let requested = try await store.requestImportedRawVersions(batch)
                guard requested > 0 else {
                    // It brought no RAW: it asks for nothing.
                    let nothing = Outcome(trashBatch: MediaTrashBatchID(), importBatch: batch)
                    importWaiters.removeValue(forKey: batch)?.forEach { $0.resume(returning: nothing) }
                    continue
                }
                requestedImports.insert(batch)
                if cancelledImports.remove(batch) != nil {
                    await cancel(batch)
                }
            } catch {
                // The import's own row stands, and the next launch asks again.
                log("importRequestFailed", error)
                importWaiters.removeValue(forKey: batch)?.forEach { $0.resume(returning: nil) }
            }
        }
    }

    private func drain() async {
        while !isShuttingDown {
            await requestCopiedImports()
            let requests: [RawVersionRequest]
            do {
                requests = try await store.backgroundReads.rawVersionRequests()
            } catch {
                // Not an empty queue: the requests stand, and the next wake reads them again.
                log("readFailed", error)
                releaseImportWaiters()
                return
            }
            finishOutcomes(besides: Set(requests.map(\.trashBatch)))
            let waiting = Set(requests.filter { $0.choice.converts != nil }.map(\.raw))
            if waiting != published {
                published = waiting
                eventContinuation.yield(.waiting(waiting))
            }
            guard let request = requests.first else {
                finishedInRun = 0
                eventContinuation.yield(.progress(nil))
                return
            }
            let converts = requests.contains { $0.choice.converts != nil }
            eventContinuation.yield(.progress(
                converts ? Progress(finished: finishedInRun, total: finishedInRun + requests.count) : nil
            ))
            switch await decide(request) {
            case .decided:
                finishedInRun += 1
            case .again:
                continue
            case .blocked:
                releaseImportWaiters()
                return
            }
        }
    }

    /// Answers every waiting import that its versions are not known: its card keeps its files.
    private func releaseImportWaiters() {
        let waiters = importWaiters.values.flatMap(\.self)
        importWaiters.removeAll()
        waiters.forEach { $0.resume(returning: nil) }
    }

    private enum Decision {
        case decided
        /// The photo changed while it was developed: it is read and decided again.
        case again
        /// The catalog could not take the decision: the request waits for the next wake or launch.
        case blocked
    }

    private struct ShotChanged: Error {}

    /// Reports each batch none of whose photos is left to decide.
    private func finishOutcomes(besides open: Set<MediaTrashBatchID>) {
        for (batch, outcome) in outcomes where !open.contains(batch) {
            outcomes[batch] = nil
            OtosLog.mediaIO.noticeOperation("rawVersions.queue", phase: "finish", fields: [
                "trashBatch": "\(batch.unixMilliseconds)",
                "importBatch": outcome.importBatch.map { "\($0.unixMilliseconds)" } ?? "none",
                "converted": "\(outcome.converted)", "trashed": "\(outcome.trashed.count)",
                "failed": "\(outcome.failures.count)", "stopped": "\(outcome.stopped)",
                "reasons": Set(outcome.failures.values.map(\.rawValue)).sorted().joined(separator: ","),
            ])
            eventContinuation.yield(.finished(outcome))
            if let importBatch = outcome.importBatch {
                requestedImports.remove(importBatch)
                importWaiters.removeValue(forKey: importBatch)?.forEach { $0.resume(returning: outcome) }
            }
        }
    }

    private func decide(_ request: RawVersionRequest) async -> Decision {
        var outcome = outcomes[request.trashBatch] ?? Outcome(trashBatch: request.trashBatch, importBatch: request.importBatch)
        do {
            var failure: Failure?
            var converted = false
            var hidden: [MediaAssetID] = []
            var carries: [DuplicateCarry] = []
            switch try await store.backgroundReads.rawShot(for: request) {
            case let .shot(shot):
                do {
                    let conversion = try await conversionDue(for: shot, request)
                    converted = conversion != nil
                    let letGo = RawVersionPolicy.letGo(shot, request.choice, converted: conversion)
                    let kept = RawVersionPolicy.kept(shot, lettingGo: letGo, converted: conversion)
                    if !letGo.isEmpty, kept.map(Self.isInLibrary) != true {
                        throw Failure.unavailable
                    }
                    hidden = try await store.settleRawVersions(request, lettingGo: letGo, keeping: kept)
                    if let kept {
                        carries = hidden.map { DuplicateCarry(from: $0, to: kept, work: .choice) }
                    }
                } catch let caught as Failure {
                    failure = caught
                    _ = try await store.settleRawVersions(request, lettingGo: [], keeping: nil)
                }
            case .none:
                // Gone since it was asked for, or two RAWs of its folder share its name.
                OtosLog.mediaIO.noticeOperation("rawVersions.queue", phase: "noShot", fields: [
                    "id": request.raw.relativePath.rawValue,
                ])
                _ = try await store.settleRawVersions(request, lettingGo: [], keeping: nil)
            case .withdrawn:
                return .again
            }
            // The outcome is read again: a cancel may have marked it while this photo was made.
            outcome = outcomes[request.trashBatch] ?? outcome
            outcome.converted += converted ? 1 : 0
            outcome.failures[request.raw] = failure
            outcome.trashed += hidden
            outcome.carries += carries
            outcomes[request.trashBatch] = outcome
            if !hidden.isEmpty {
                eventContinuation.yield(.letGo(batch: request.trashBatch, ids: hidden))
                trashKick()
            }
            return .decided
        } catch is ShotChanged {
            return .again
        } catch is CancellationError {
            // Withdrawn while it was developed, or the queue is ending; `cancel` recorded which
            // command stopped.
            return isShuttingDown ? .blocked : .again
        } catch {
            log("decideFailed", error, request.raw)
            return .blocked
        }
    }

    // MARK: - Converting

    /// The conversion `request` asks for, made and catalogued; nil when none is due.
    private func conversionDue(
        for shot: RawShot, _ request: RawVersionRequest
    ) async throws -> MediaAssetID? {
        guard let format = request.choice.converts, RawVersionPolicy.converts(shot, request.choice) else { return nil }
        let start = ContinuousClock.now
        let raw = shot.raw
        let root = raw.libraryRootPath.url
        guard FreeSpaceFloor.admits(Self.largestConversion, available: volumeCapacity(root)) else { throw Failure.outOfSpace }
        guard await materialization.ensureLocal(.init(id: raw, sourceSize: nil, isVideo: false, priority: .command)).isLocal,
              FileMaterialization.status(of: raw.fileURL) == .materialized
        else {
            throw Failure.unavailable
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
            // Its library may have been renamed or reorganized, or the user may have cancelled,
            // while this photo was developed.
            let current = try await store.backgroundReads.rawShot(for: request)
            guard current != .withdrawn else { throw CancellationError() }
            guard current == .shot(shot) else { throw ShotChanged() }
            result = try await .success(publish(staged, of: shot, format: format, recipe: recipe, under: lease))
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

    /// The recipe a rendering of the RAW is drawn with now, as enrichment decides it (ADR 0075).
    private func recipe(for raw: MediaAssetID) async throws -> EditRecipe {
        let edit = try await store.backgroundReads.renderingEdit(for: raw)
        guard edit.appliesAuto(to: raw.fileURL) else { return edit.recipe }
        // Vivid's values are the same for every RAW (ADR 0088).
        guard edit.defaultAuto.raw != .vivid else { return EditRecipe.neutral.vivid }
        do {
            return try await readAuto(raw.fileURL) ?? edit.recipe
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
            rendered.image, gain: rendered.gain, as: format.type, quality: 0.92, metadataOf: raw,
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
