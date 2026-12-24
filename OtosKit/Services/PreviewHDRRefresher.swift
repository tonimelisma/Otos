import Foundation
import ImageIO
import OSLog

/// Preview HDR refresh guide (ADR 0087, ENR-041)
///
/// Gives the previews an Otos without HDR stored their gain maps, and the RAWs' an Otos that lit
/// them otherwise stored the ones they have now (v100 to v102, ADR 0094). Every rendering it makes now
/// says whether the photo is HDR; a row whose preview was rendered before says nothing
/// (`media_asset.preview_hdr_owed`), and this owner answers for it: a RAW, and a file whose
/// header says it is HDR (`OriginalHeader.hdrForm`), is rendered again with the edit it has; any
/// other still is settled by its header alone, about a millisecond.
///
/// It pays only for bytes already on this Mac, as `MetadataRefresher` does: a row whose original
/// is cloud-only stays owed and keeps its SDR preview until the first launch that finds the
/// original here. Nothing is downloaded for HDR.
///
/// The new thumbnail and preview replace the old under the same revision and stamp
/// (`CatalogStore.applyRenderedEditProducts`), so the photo's thumbnail is still the same one to
/// all that is read from it (`StoredThumbnailSQL`): no signature, embedding, description or face
/// is made again. A photo edited, or a file changed, meanwhile keeps what that wrote.
///
/// One pass per launch, after the metadata re-read, a photo at a time on the background render
/// lane, so a photo on screen never waits for it. A pass cut short by a quit goes on at the next
/// launch, since each photo settled is written as it is. A photo that cannot be read now is the
/// next launch's; one no decoder reads keeps the preview it has and is settled.
actor PreviewHDRRefresher: QuiescentOwner {
    private let store: CatalogStore
    private let thumbnailDirectory: URL?
    private let locality: @Sendable (MediaAssetID) async -> OriginalLocality
    private let pageSize: Int
    private var task: Task<PreviewHDRRefreshSummary, Never>?
    let activity = OwnerActivity(owner: "previewHDR")

    init(
        store: CatalogStore,
        thumbnailDirectory: URL?,
        locality: @escaping @Sendable (MediaAssetID) async -> OriginalLocality,
        pageSize: Int = 64
    ) {
        self.store = store
        self.thumbnailDirectory = thumbnailDirectory
        self.locality = locality
        self.pageSize = pageSize
    }

    /// Runs this launch's pass; a second call joins the first.
    @discardableResult
    func refresh() async -> PreviewHDRRefreshSummary {
        if let task {
            return await task.value
        }
        let answering = activity.request()
        activity.beginPass()
        let pass = Task {
            let summary = await runPass()
            activity.endPass(covering: Task.isCancelled ? nil : answering)
            settleQuiescence()
            return summary
        }
        task = pass
        return await pass.value
    }

    /// Settles one photo now, while its original is on this Mac: a RAW downloaded to be
    /// converted, before it leaves again (ADR 0096). Nothing when its preview owes nothing.
    func refresh(_ id: MediaAssetID) async {
        guard let directory = thumbnailDirectory else { return }
        do {
            guard let candidate = try await store.backgroundReads.previewHDRCandidate(for: id) else { return }
            switch await Self.answer(candidate, directory: directory, locality: locality) {
            case let .rendered(products):
                _ = await store.applyRenderedEditProducts(products)
            case .keepsItsPreview:
                _ = try await store.settlePreviewHDR([candidate])
            case .notNow:
                break
            }
        } catch {
            OtosLog.rendering.errorOperation("preview.hdr", phase: "photoFailed", fields: [
                "relativePath": id.relativePath.rawValue, "error": String(describing: error),
            ])
        }
    }

    /// One pass a launch: nothing rings it again.
    func ringIdle() {}

    func shutdown() {
        task?.cancel()
    }

    private func runPass() async -> PreviewHDRRefreshSummary {
        let start = ContinuousClock.now
        var summary = PreviewHDRRefreshSummary()
        guard let directory = thumbnailDirectory else { return summary }
        var cursor: MediaAssetID?
        while !Task.isCancelled {
            do {
                let page = try await store.backgroundReads.previewHDRCandidates(after: cursor, limit: pageSize)
                activity.read(rows: page.count)
                guard let last = page.last else { break }
                cursor = last.id
                var settled: [PreviewHDRCandidate] = []
                for candidate in page where !Task.isCancelled {
                    switch await Self.answer(candidate, directory: directory, locality: locality) {
                    case let .rendered(products):
                        if await store.applyRenderedEditProducts(products) {
                            summary.rendered += 1
                            activity.wrote(1)
                        }
                    case .keepsItsPreview:
                        settled.append(candidate)
                    case .notNow:
                        summary.skipped += 1
                    }
                }
                let written = try await store.settlePreviewHDR(settled)
                summary.settled += written
                activity.wrote(written)
            } catch {
                summary.failed = true
                OtosLog.rendering.errorOperation("preview.hdr", phase: "failed", fields: ["error": String(describing: error)])
                break
            }
        }
        OtosLog.rendering.noticeOperation("preview.hdr", phase: Task.isCancelled ? "cancelled" : "finish", fields: [
            "rendered": "\(summary.rendered)",
            "settled": "\(summary.settled)",
            "skipped": "\(summary.skipped)",
            "failed": "\(summary.failed)",
            "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
        ])
        return summary
    }

    private enum Answer: Sendable {
        case rendered(RenderedEditProducts)
        /// The stored preview is all there is to show: the photo is SDR, or no decoder reads it.
        case keepsItsPreview
        /// The original is not on this Mac, or could not be read now.
        case notNow
    }

    /// The file's own materialization is re-checked immediately before it is read, so the read
    /// never downloads one evicted since `locality` answered.
    @concurrent
    private static func answer(
        _ candidate: PreviewHDRCandidate,
        directory: URL,
        locality: @Sendable (MediaAssetID) async -> OriginalLocality
    ) async -> Answer {
        let id = candidate.id
        let url = id.fileURL
        guard await locality(id) == .local, FileMaterialization.status(of: url) == .materialized else {
            return .notNow
        }
        if !candidate.isRAW {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) > 0
            else {
                return .notNow
            }
            guard OriginalHeader.hdrForm(source) != nil else { return .keepsItsPreview }
        }
        do {
            return try await ImageRenderer.background.render(
                url, longEdge: ThumbnailStore.previewMaxPixelSize, recipe: candidate.recipe
            ) { rendered in
                // Its HDR could not be rendered now: it stays owed.
                guard !rendered.hdr.isOwed else { return .notNow }
                // A file that turns out SDR keeps a preview as good. A RAW with no light above
                // white may have one lit otherwise, so it is replaced.
                guard rendered.hdr.shown != nil || candidate.isRAW else { return .keepsItsPreview }
                guard let staged = MediaEnricher.stage(
                    rendered.image, gain: rendered.hdr.shown, decoder: rendered.decoder.rawValue, id: id, directory: directory
                ) else { return .notNow }
                return .rendered(RenderedEditProducts(
                    id: id, revision: candidate.revision, sourceSize: candidate.sourceSize,
                    sourceMTimeSeconds: candidate.sourceMTimeSeconds, thumbnail: staged.thumbnail, preview: staged.preview
                ))
            }
        } catch is ImageRenderer.RenderError {
            return .keepsItsPreview
        } catch {
            OtosLog.rendering.noticeOperation("preview.hdr", phase: "unread", fields: [
                "relativePath": id.relativePath.rawValue, "error": String(describing: error),
            ])
            return .notNow
        }
    }
}

/// What one pass did, for its log line and its tests.
nonisolated struct PreviewHDRRefreshSummary: Equatable, Sendable {
    /// HDR photos given a preview with a gain map.
    var rendered = 0
    /// Photos that keep the preview they have.
    var settled = 0
    /// Photos whose original is not on this Mac or could not be read now.
    var skipped = 0
    var failed = false
}
