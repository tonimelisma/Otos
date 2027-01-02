import Foundation
import OSLog

/// Export intents guide
///
/// File ▸ Export… (⇧⌘E) writes the current targets into a folder the person chooses
/// (ADR 0038). The sheet edits `exportSettings`, which are remembered across launches;
/// Export submits one request to an ordered, lossless lane (`exportStream`) with one
/// consumer, which:
/// 1. checks the folder still exists and reads the targets' details;
/// 2. exports them one after another through `MediaExporter`, publishing
///    `exportProgress` (the status bar's "Exporting 3 photos", M of N, with Cancel);
/// 3. reports what did not go as asked (`exportReport`): photos that could not be
///    exported, the free-space floor, or a folder that went away.
///
/// A photo that fails does not stop the others: what was exported stays exported, and the
/// report says how many did not. The floor and a vanished folder stop the job, because
/// every later photo would meet the same wall. Each request's work is a task of its own
/// (`exportWork`), so Cancel stops it where it is: the item being written is dropped with
/// its scratch folder, so no partial file reaches the folder, and the photos already
/// written stay, as with any copy the person stopped. An item that takes long work (an
/// edited video's encode, Dolby Vision metadata for an HLG video) reports its seconds through a newest-wins stream the
/// work drains on the main actor, so the bar fills through it.
nonisolated struct ExportRequest: Sendable {
    let ids: [MediaAssetID]
    let settings: ExportSettings
    let folder: URL
    let generation: UInt64
}

/// The export being written, as the status bar shows it.
nonisolated struct ExportProgress: Equatable, Sendable {
    let completed: Int
    let total: Int
    let generation: UInt64
    /// The item being written, while it takes long work.
    var item: ExportItemProgress?

    var title: String {
        "Exporting \(total == 1 ? "1 photo" : "\(total) photos")"
    }

    /// L3 while a video is encoded or its Dolby Vision metadata generated:
    /// `Encoding video: 0:12 of 0:45`, `Adding Dolby Vision: 0:12 of 0:45`.
    var detail: String? {
        item?.detail
    }

    /// The bar's fill, in items: those written plus the share of the current one done.
    var value: Double {
        Double(completed) + (item?.fraction ?? 0)
    }
}

/// One export request's work, which Cancel stops.
nonisolated struct ExportWork: Sendable {
    let generation: UInt64
    let task: Task<ExportResult, Never>
}

/// What an export request wrote, and why it ended early, if it did.
nonisolated struct ExportResult: Sendable {
    let exported: [URL]
    let failed: Int
    let stop: ExportStop?
}

/// An export that did not do everything it was asked: the alert's title and message, and
/// the files it did write, which Show in Finder reveals.
nonisolated struct ExportReport: Equatable, Sendable {
    let title: String
    let message: String
    let exported: [URL]
}

/// The sheet's subject: the targets it was opened for.
nonisolated struct ExportSheet: Equatable, Sendable {
    let ids: [MediaAssetID]

    var title: String {
        "Export \(ids.count == 1 ? "1 Photo" : "\(ids.count) Photos")"
    }
}

extension CatalogWindowViewModel {
    /// File ▸ Export…: opens the sheet for the hand-off targets.
    func beginExport() {
        let ids = targetIDs(.handOff)
        guard !ids.isEmpty else { return }
        exportSheet = ExportSheet(ids: ids)
    }

    var canExport: Bool {
        exportSheet == nil && !currentTargetFileURLs.isEmpty
    }

    func setExportSettings(_ settings: ExportSettings) {
        let settings = settings.clamped
        guard settings != exportSettings else { return }
        exportSettings = settings
        ExportSettingsStore.save(settings, defaults: preferences)
    }

    func setExportDestination(_ folder: URL) {
        var settings = exportSettings
        settings.destination = folder
        setExportSettings(settings)
    }

    func cancelExportSheet() {
        exportSheet = nil
    }

    /// The sheet's Export: submits the sheet's targets with the settings as they stand.
    func confirmExport() {
        guard let sheet = exportSheet, let folder = exportSettings.destination else { return }
        exportSheet = nil
        exportRequested &+= 1
        submittedExportCount += 1
        reportExportWork()
        exportContinuation.yield(ExportRequest(
            ids: sheet.ids, settings: exportSettings, folder: folder, generation: exportRequested
        ))
        OtosLog.ui.noticeOperation("export.submit", phase: "submitted", fields: [
            "count": "\(sheet.ids.count)",
            "format": exportSettings.format.rawValue,
            "longEdge": exportSettings.outputLongEdge.map(String.init) ?? "full",
            "removesLocation": "\(exportSettings.removesLocation)",
            "generation": "\(exportRequested)",
        ])
    }

    /// The status bar's Cancel: the export stops where it is, the item being written with it.
    func cancelExport() {
        guard let progress = exportProgress else { return }
        if let work = exportWork, work.generation == progress.generation {
            work.task.cancel()
        }
        exportProgress = nil
        OtosLog.ui.noticeOperation("export.cancel", phase: "requested", fields: [
            "generation": "\(progress.generation)",
        ])
    }

    /// True once every submitted export has finished, stopped or been cancelled.
    var hasSettledExports: Bool {
        handledExportCount == submittedExportCount
    }

    /// An export cut short leaves files unwritten and says nothing, so an update waits for it.
    private func reportExportWork() {
        catalogStore.operationalWork.report(.export, inFlight: !hasSettledExports, cause: "exports")
    }

    func dismissExportReport() {
        exportReport = nil
    }

    /// The report's Show in Finder: the files this export wrote.
    func revealExportedFiles() {
        guard let report = exportReport else { return }
        exportReport = nil
        workspace.revealInFinder(report.exported)
    }

    /// The lane's one consumer. Each request's work is a task of its own, so Cancel can stop
    /// it, and it is cancelled with the lane at teardown.
    func startExport() {
        exportTask = Task { [weak self, exportStream] in
            for await request in exportStream {
                guard !Task.isCancelled, let work = self?.beginExport(request) else { break }
                let result = await withTaskCancellationHandler {
                    await work.task.value
                } onCancel: {
                    work.task.cancel()
                }
                self?.finishExport(request, work: work, result: result)
            }
        }
    }

    private func beginExport(_ request: ExportRequest) -> ExportWork {
        let reader = tileDetailReader
        let materialization = materializationCoordinator
        let volumeCapacity = volumeCapacity
        let task = Task { [weak self, reader, materialization, volumeCapacity] () -> ExportResult in
            self?.beginExportProgress(request)
            guard await MediaExporter.isAvailableFolder(request.folder) else {
                return ExportResult(exported: [], failed: 0, stop: .folderUnavailable)
            }
            let details: [MediaAssetID: MediaTileDetail]
            do {
                details = try await reader.details(for: request.ids)
            } catch {
                // The reader logged it; an unread target cannot be exported as edited.
                return ExportResult(exported: [], failed: request.ids.count, stop: Task.isCancelled ? .cancelled : nil)
            }
            var exported: [URL] = []
            var failed = 0
            for id in request.ids {
                guard !Task.isCancelled else {
                    return ExportResult(exported: exported, failed: failed, stop: .cancelled)
                }
                let (updates, continuation) = AsyncStream<ExportItemProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
                async let outcome = Self.exportItem(
                    EditedMediaItem(id: id, detail: details[id]),
                    request: request,
                    materialization: materialization,
                    volumeCapacity: volumeCapacity,
                    updates: continuation
                )
                for await update in updates {
                    self?.showExportItemProgress(request, update)
                }
                let stop: ExportStop?
                switch await outcome {
                case let .exported(url):
                    exported.append(url)
                    stop = nil
                case .failed:
                    failed += 1
                    stop = nil
                case .belowFloor:
                    stop = .belowFloor
                case .folderUnavailable:
                    stop = .folderUnavailable
                case .outOfSpace:
                    stop = .outOfSpace
                case .cancelled:
                    stop = .cancelled
                }
                if let stop {
                    return ExportResult(exported: exported, failed: failed, stop: stop)
                }
                self?.advanceExportProgress(request)
            }
            return ExportResult(exported: exported, failed: failed, stop: Task.isCancelled ? .cancelled : nil)
        }
        let work = ExportWork(generation: request.generation, task: task)
        exportWork = work
        return work
    }

    /// One item, off the main actor; its long-work progress goes into `updates`, which ends
    /// when the item does.
    @concurrent
    private nonisolated static func exportItem(
        _ item: EditedMediaItem,
        request: ExportRequest,
        materialization: any MaterializationRequesting,
        volumeCapacity: @escaping VolumeCapacityReader,
        updates: AsyncStream<ExportItemProgress>.Continuation
    ) async -> ExportOutcome {
        defer { updates.finish() }
        return await MediaExporter.export(
            item,
            settings: request.settings,
            to: request.folder,
            materialization: materialization,
            volumeCapacity: volumeCapacity,
            progress: { updates.yield($0) }
        )
    }

    private func beginExportProgress(_ request: ExportRequest) {
        exportProgress = ExportProgress(completed: 0, total: request.ids.count, generation: request.generation)
    }

    private func showExportItemProgress(_ request: ExportRequest, _ item: ExportItemProgress) {
        guard let progress = exportProgress, progress.generation == request.generation else { return }
        exportProgress = ExportProgress(
            completed: progress.completed, total: progress.total, generation: progress.generation, item: item
        )
    }

    private func advanceExportProgress(_ request: ExportRequest) {
        guard let progress = exportProgress, progress.generation == request.generation else { return }
        exportProgress = ExportProgress(
            completed: min(progress.completed + 1, progress.total),
            total: progress.total,
            generation: progress.generation
        )
    }

    /// Applies a request's result, synchronously, on the identity it started for.
    private func finishExport(_ request: ExportRequest, work: ExportWork, result: ExportResult) {
        handledExportCount += 1
        reportExportWork()
        if exportWork?.generation == work.generation {
            exportWork = nil
        }
        if exportProgress?.generation == request.generation {
            exportProgress = nil
        }
        // A Cancel that arrived after the work returned still wins.
        let stop: ExportStop? = work.task.isCancelled ? .cancelled : result.stop
        let exported = result.exported
        let failed = result.failed
        exportReport = Self.exportReport(
            requested: request.ids.count, exported: exported, failed: failed, stop: stop, folder: request.folder
        )
        OtosLog.ui.noticeOperation("export.complete", phase: stop.map { "\($0)" } ?? "finished", fields: [
            "requested": "\(request.ids.count)",
            "exported": "\(exported.count)",
            "failed": "\(failed)",
            "generation": "\(request.generation)",
        ])
    }

    /// What the person is told when an export did not do everything asked; nil when it did,
    /// or when they cancelled it.
    nonisolated static func exportReport(
        requested: Int,
        exported: [URL],
        failed: Int,
        stop: ExportStop?,
        folder: URL
    ) -> ExportReport? {
        let title = "Exported \(exported.count) of \(requested) \(requested == 1 ? "Photo" : "Photos")"
        switch stop {
        case .cancelled:
            return nil
        case .folderUnavailable:
            return ExportReport(
                title: exported.isEmpty ? "Couldn’t Export" : title,
                message: "The folder “\(folder.lastPathComponent)” isn’t available. Choose another folder and export again.",
                exported: exported
            )
        case .belowFloor:
            return ExportReport(
                title: title,
                message: "Export stopped to keep 5 GB free on the disk.",
                exported: exported
            )
        case .outOfSpace:
            return ExportReport(
                title: exported.isEmpty ? "Couldn’t Export" : title,
                message: "Export stopped because the disk is full. Free up space and export again.",
                exported: exported
            )
        case nil:
            guard failed > 0 else { return nil }
            let photos = failed == 1 ? "One photo couldn’t be exported. Its original" : "\(failed) photos couldn’t be exported. Their originals"
            return ExportReport(title: title, message: "\(photos) may be unavailable.", exported: exported)
        }
    }
}

/// Why an export ended before its last photo.
nonisolated enum ExportStop: Equatable, Sendable {
    case cancelled
    case belowFloor
    case folderUnavailable
    /// A write was refused for space (the disk filled faster than the floor check saw).
    case outOfSpace
}
