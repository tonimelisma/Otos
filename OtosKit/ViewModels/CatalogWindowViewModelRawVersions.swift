import Foundation
import OSLog

/// RAW versions in the window (ADR 0089, ADR 0091)
///
/// Photo ▸ Manage RAW Versions… opens a sheet over the photos with a RAW among the current
/// targets, says what its choices would do before they are done, and writes them to the Store
/// as the photos' wishes; `RawVersionCoordinator` makes the files match, for the command and for
/// imports alike. What it reports back is consumed here once: its progress is the status bar's,
/// the files it lets go join the window's Move to Trash undo, one entry per command or import,
/// and the photos it had to leave as they are become one alert.
///
/// Opening, submitting, pausing and resuming travel in one ordered stream with one consumer.
nonisolated enum RawVersionIntent: Sendable {
    case open([MediaAssetID])
    case submit([MediaAssetID], RawVersionChoice, MediaTrashBatchID)
    /// The status bar's Pause: every wish is kept, and none worked on.
    case pause
    case resume
}

/// The status bar while RAWs are converted (DES-094, APP-120): what it says and what its
/// button does.
nonisolated struct RawConversionBar: Equatable, Sendable {
    nonisolated enum Action: Equatable, Sendable {
        case pause
        case resume

        var title: String {
            switch self {
            case .pause: "Pause"
            case .resume: "Resume"
            }
        }
    }

    let title: String
    let detail: String?
    let completed: Int
    let total: Int
    let action: Action

    init(_ progress: RawVersionCoordinator.Progress) {
        let converting = progress.total - progress.finished
        if converting > 0 || progress.paused == 0 {
            title = "Converting \(Self.photos(progress.total))"
            detail = progress.paused > 0 ? "\(progress.paused.formatted()) more paused" : nil
            completed = progress.finished
            total = progress.total
            action = .pause
        } else {
            title = "Converting paused"
            detail = "\(Self.photos(progress.paused)) waiting"
            completed = progress.finished
            total = progress.finished + progress.paused
            action = .resume
        }
    }

    private static func photos(_ count: Int) -> String {
        count == 1 ? "1 RAW photo" : "\(count.formatted()) RAW photos"
    }
}

/// The sheet's subject and choices.
nonisolated struct RawVersionSheet: Equatable, Sendable {
    let shots: [ManagedRawShot]
    /// What the RAWs weigh that are not on this Mac; nil when that could not be read.
    let download: PartialByteCount?
    var choice: RawVersionChoice

    var title: String {
        "Manage RAW Versions of \(shots.count == 1 ? "1 Photo" : "\(shots.count.formatted()) Photos")"
    }

    /// The shots the choices do something to: a photo still waiting to be converted is one, since
    /// the choices take the place of its wish.
    var changed: [RawShot] {
        shots.filter { $0.isWaiting || RawVersionPolicy.changes($0.shot, choice) }.map(\.shot)
    }

    /// Waiting photos the choices leave as they are, which ends their wait.
    private var keptAsTheyAre: Int {
        shots.count { $0.isWaiting && !RawVersionPolicy.changes($0.shot, choice) }
    }

    var summary: RawVersionSummary {
        RawVersionPolicy.summary(of: shots.map(\.shot), choice)
    }

    var actionTitle: String {
        if summary.converted == 0, summary.trashed == 0, keptAsTheyAre > 0 {
            return "Keep As Is"
        }
        return summary.converted > 0 || summary.trashed == 0 ? "Convert" : "Move to Trash"
    }

    /// Edits that go to the Trash with their RAW, since no conversion shows them.
    var lostEdits: Int {
        shots.count { managed in
            managed.hasEdit && RawVersionPolicy.losesEdit(managed.shot, choice)
        }
    }

    /// What there is to know beyond the sentence, one line each, at most two: `look` is the Auto
    /// unedited RAWs get, which their conversions show, and a conversion loses no edit.
    func notes(look: AutoKind?) -> [String] {
        var lines: [String] = []
        if shots.contains(where: { !$0.hasEdit && RawVersionPolicy.converts($0.shot, choice) }) {
            lines.append(look.map { "Unedited photos are converted with \($0.title) Auto." }
                ?? "Unedited photos are converted without Auto.")
        }
        if keptAsTheyAre > 0 {
            lines.append(keptAsTheyAre == 1
                ? "1 photo waiting to be converted is kept as it is."
                : "\(keptAsTheyAre.formatted()) photos waiting to be converted are kept as they are.")
        }
        if lostEdits > 0 {
            lines.append(lostEdits == 1
                ? "The edits of 1 photo are on its RAW and go to the Trash with it."
                : "The edits of \(lostEdits.formatted()) photos are on their RAWs and go to the Trash with them.")
        }
        if let download, download.knownBytes > LargeTrashDownloadPrompt.thresholdBytes,
           summary.converted > 0 || summary.raws > 0
        {
            let size = ImportBarByteFormat.string(bytes: download.knownBytes)
            lines.append("\(download.isExact ? size : "At least \(size)") of RAWs is downloaded first.")
        }
        return lines
    }
}

/// Photos the queue left as they are, for the alert.
nonisolated struct RawVersionReport: Equatable, Sendable {
    var failures: [MediaAssetID: RawVersionCoordinator.Failure]

    var title: String {
        failures.count == 1 ? "1 RAW Photo Was Left as It Is" : "\(failures.count.formatted()) RAW Photos Were Left as They Are"
    }

    var message: String {
        let reasons = Set(failures.values)
        var lines: [String] = []
        if reasons.contains(.outOfSpace) {
            lines.append("There isn’t enough free space to convert them.")
        }
        if reasons.contains(.unavailable) {
            lines.append("Some files aren’t available now. Their disk may be disconnected, or their download failed.")
        }
        if reasons.contains(.undecodable) {
            lines.append("Some RAWs couldn’t be read.")
        }
        if reasons.contains(.notWritten) {
            lines.append("Some conversions couldn’t be saved in the library.")
        }
        return (lines + ["All their versions were kept."]).joined(separator: " ")
    }
}

extension CatalogWindowViewModel {
    /// Whether a photo with a RAW in a library is among the targets.
    var canManageRawVersions: Bool {
        guard rawVersionSheet == nil, showsSelectedScope, !showsDuplicatesList else { return false }
        let libraries = Set(parts.libraries.filter { $0.root.kind == .library }.map(\.path))
        let stacks = parts.gridStacks
        return targetIDs(.current).contains { id in
            libraries.contains(id.libraryRootPath)
                && stacks.files(reachedThrough: id).contains { ImageRenderer.isRAW($0.fileURL) }
        }
    }

    /// Photo ▸ Manage RAW Versions…: reads the targets' shots, then opens the sheet.
    func beginManagingRawVersions() {
        guard canManageRawVersions else { return }
        rawVersionContinuation.yield(.open(targetIDs(.current).flatMap(parts.gridStacks.files(reachedThrough:))))
    }

    func setRawVersionSheet(_ sheet: RawVersionSheet) {
        guard rawVersionSheet != nil else { return }
        rawVersionSheet = sheet
    }

    func cancelRawVersionSheet() {
        rawVersionSheet = nil
    }

    /// The sheet's Convert or Move to Trash.
    func confirmRawVersions() {
        guard let sheet = rawVersionSheet else { return }
        rawVersionSheet = nil
        let raws = sheet.changed.map(\.raw)
        guard !raws.isEmpty else { return }
        rawVersionContinuation.yield(.submit(raws, sheet.choice, MediaTrashBatchID()))
    }

    /// The converting bar's button.
    func rawConversionBarAction(_ action: RawConversionBar.Action) {
        rawVersionContinuation.yield(action == .pause ? .pause : .resume)
    }

    func dismissRawVersionReport() {
        rawVersionReport = nil
    }

    /// The tiles of the report's photos in the shown scope, a RAW behind its photo's shown file
    /// by that file.
    var shownRawVersionFailures: [MediaAssetID] {
        guard let report = rawVersionReport else { return [] }
        let shownFor = parts.gridStacks.shownForHiddenMember
        let tiles = Set(report.failures.keys.map { shownFor[$0] ?? $0 })
        return parts.mediaGrid.orderedAssetIDs.filter(tiles.contains)
    }

    /// The report's Show Photos.
    func showRawVersionFailures() {
        let shown = shownRawVersionFailures
        rawVersionReport = nil
        selectAssets(shown)
    }

    /// Starts the queue, which first finishes what an earlier run left, and the one consumer of
    /// each stream. Both hold the view model weakly across their waits.
    func startRawVersions() {
        guard rawVersionIntentTask == nil else { return }
        let coordinator = rawVersionCoordinator
        rawVersionEventTask = Task { [weak self, coordinator] in
            await coordinator.start()
            for await event in coordinator.events {
                guard let self else { return }
                apply(event)
            }
        }
        rawVersionIntentTask = Task { [weak self, coordinator, catalogStore, mediaTrashCoordinator, rawVersionStream] in
            for await intent in rawVersionStream {
                switch intent {
                case let .open(ids):
                    do {
                        let shots = try await catalogStore.windowReads.managedRawShots(among: ids)
                        let download = await mediaTrashCoordinator.downloadBytes(for: shots.map(\.shot.raw))
                        self?.openRawVersionSheet(shots, download: download)
                    } catch {
                        OtosLog.ui.errorOperation("rawVersions.sheet", phase: "readFailed", fields: [
                            "count": "\(ids.count)", "error": String(describing: error),
                        ])
                    }
                case let .submit(raws, choice, batch):
                    do {
                        try await catalogStore.wishRawVersions(raws, choice, trashBatch: batch)
                        coordinator.kick()
                    } catch {
                        OtosLog.ui.errorOperation("rawVersions.submit", phase: "failed", fields: [
                            "count": "\(raws.count)", "error": String(describing: error),
                        ])
                        self?.report(Dictionary(uniqueKeysWithValues: raws.map { ($0, .notWritten) }))
                    }
                case .pause:
                    await coordinator.pause()
                case .resume:
                    await coordinator.resume()
                }
                if self == nil {
                    return
                }
            }
        }
    }

    private func openRawVersionSheet(_ shots: [ManagedRawShot], download: PartialByteCount?) {
        guard !shots.isEmpty, rawVersionSheet == nil else { return }
        rawVersionSheet = RawVersionSheet(
            shots: shots, download: download,
            choice: RawVersionChoice(converts: importPreferences.rawVersions.converts ?? .heif, keeps: .all)
        )
    }

    private func apply(_ event: RawVersionCoordinator.Event) {
        switch event {
        case let .progress(progress):
            if rawVersionProgress != progress {
                rawVersionProgress = progress
            }
        case let .waiting(raws):
            rawConversionsWaiting = raws
        case let .letGo(batch, ids):
            adoptLetGo(ids, behind: batch)
        case let .finished(outcome):
            registerLetGoUndo(batch: outcome.trashBatch, ids: outcome.trashed, carries: outcome.carries)
            report(outcome.failures)
        }
    }

    /// Joins what an alert not yet read already says.
    private func report(_ failures: [MediaAssetID: RawVersionCoordinator.Failure]) {
        guard !failures.isEmpty else { return }
        rawVersionReport = RawVersionReport(
            failures: (rawVersionReport?.failures ?? [:]).merging(failures) { _, new in new }
        )
    }
}
