import Foundation
import MediaMetadata
import OSLog

/// Metadata refresh guide
///
/// MediaMetadata raises `MediaMetadataReader.extractionRevision(for:)` for a format family
/// whenever the same bytes of that family can read differently (ADR 0039). Every metadata
/// record carries its family's revision at the read; this owner re-reads library rows whose
/// record an older reading produced, so a parser fix reaches the catalog without a
/// hand-written migration per fix, and only for the families it touched.
///
/// It pays only for bytes already on this Mac. A row whose original is cloud-only is
/// skipped, never downloaded: re-reading a whole cloud library for a parser fix would move
/// hundreds of gigabytes to correct a few fields (`docs/research/2026-10-25-mediametadata-0.7.md`).
/// A skipped row is offered again on the next pass, so it is re-read once it is local.
///
/// One exception: a record that may be one file of a photo several files make — half of a
/// Live Photo (ADR 0041), a file of an iPhone shutter press (ADR 0052) — whose other files
/// cannot be found without its bytes (`AssetEnrichmentSQL.mayCompleteAPhotoSQL`). This pass
/// reads nothing for it; it hands the row to enrichment
/// (`CatalogStore.requestEnrichmentDownload`), which downloads it once and derives every
/// product from that one read.
///
/// One pass per launch, started with enrichment. The pass walks candidates in path order
/// through the store's cursor, asks the shared materializer where each original is
/// (`locality(of:)`, ADR 0046 §4) and reads only a local one, re-checking the file's
/// materialization immediately before its read, reads on the cooperative pool off this actor (`@concurrent`), and hands records
/// to `CatalogStore.applyMetadataRefresh`, which writes one only while its row still has
/// the signature it was read at. The actor holds the pass's task and its `OwnerActivity`: the
/// launch's pass is its one request, covered when the pass ends however it ended but torn
/// down — a failure is logged and its rows are the next launch's pass's, like a skipped row —
/// so the refresher is quiescent once that pass is done and nothing rings it again
/// (`QuiescentOwner`).
actor MetadataRefresher: QuiescentOwner {
    private let store: CatalogStore
    private let locality: @Sendable (MediaAssetID) async -> OriginalLocality
    private let pageSize: Int
    private var task: Task<MetadataRefreshSummary, Never>?
    let activity = OwnerActivity(owner: "metadataRefresh")

    init(
        store: CatalogStore,
        locality: @escaping @Sendable (MediaAssetID) async -> OriginalLocality,
        pageSize: Int = 64
    ) {
        self.store = store
        self.locality = locality
        self.pageSize = pageSize
    }

    /// Starts this launch's pass; a second call joins the first.
    @discardableResult
    func refresh() async -> MetadataRefreshSummary {
        if let task {
            return await task.value
        }
        let store = store
        let locality = locality
        let pageSize = pageSize
        let answering = activity.request()
        activity.beginPass()
        let pass = Task {
            let ran = await Self.runPass(store: store, locality: locality, pageSize: pageSize)
            await self.passEnded(ran, answering: answering)
            return ran.summary
        }
        task = pass
        return await pass.value
    }

    private func passEnded(_ ran: Pass, answering: UInt64) {
        activity.work.reads += ran.work.reads
        activity.work.rows += ran.work.rows
        activity.wrote(ran.summary.written + ran.summary.downloadsRequested)
        activity.endPass(covering: ran.cancelled ? nil : answering)
        settleQuiescence()
    }

    /// What a pass did: its summary, the candidate pages it read and whether it was cancelled.
    private nonisolated struct Pass: Sendable {
        var summary = MetadataRefreshSummary()
        var work = OwnerWork()
        var cancelled = false
    }

    /// One pass a launch: nothing rings it again.
    func ringIdle() {}

    func shutdown() {
        task?.cancel()
    }

    private static func runPass(
        store: CatalogStore,
        locality: @escaping @Sendable (MediaAssetID) async -> OriginalLocality,
        pageSize: Int
    ) async -> Pass {
        let start = ContinuousClock.now
        var summary = MetadataRefreshSummary()
        var work = OwnerWork()
        var cursor: MediaAssetID?
        OtosLog.metadata.noticeOperation("metadata.refresh", phase: "start", fields: [:])
        while !Task.isCancelled {
            let page: [MetadataRefreshCandidate]
            do {
                page = try await store.backgroundReads.metadataRefreshCandidates(after: cursor, limit: pageSize)
            } catch {
                summary.failed = true
                OtosLog.metadata.errorOperation("metadata.refresh", phase: "candidatesFailed", fields: [
                    "error": String(describing: error),
                ])
                break
            }
            work.reads += 1
            work.rows += page.count
            guard let last = page.last else { break }
            cursor = last.id
            var refreshes: [MetadataRefresh] = []
            var downloads: [MetadataRefreshCandidate] = []
            for candidate in page where !Task.isCancelled {
                switch await read(candidate, locality: locality) {
                case let .read(refresh):
                    refreshes.append(refresh)
                case .notLocal where candidate.mayCompleteAPhoto:
                    downloads.append(candidate)
                case .notLocal, .retry:
                    summary.skipped += 1
                }
            }
            summary.read += refreshes.count
            do {
                summary.written += try await store.applyMetadataRefresh(refreshes)
                summary.downloadsRequested += try await store.requestEnrichmentDownload(downloads)
            } catch {
                summary.failed = true
                OtosLog.metadata.errorOperation("metadata.refresh", phase: "writeFailed", fields: [
                    "count": "\(refreshes.count)", "error": String(describing: error),
                ])
                break
            }
        }
        let cancelled = Task.isCancelled
        OtosLog.metadata.noticeOperation("metadata.refresh", phase: cancelled ? "cancelled" : "finish", fields: [
            "read": "\(summary.read)",
            "written": "\(summary.written)",
            "skipped": "\(summary.skipped)",
            "downloadsRequested": "\(summary.downloadsRequested)",
            "failed": "\(summary.failed)",
            "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
        ])
        return Pass(summary: summary, work: work, cancelled: cancelled)
    }

    private enum CandidateRead {
        case read(MetadataRefresh)
        /// The original is not on this Mac; this pass reads nothing that would download it.
        case notLocal
        /// The reader asked to retry; the row stays a candidate for the next pass.
        case retry
    }

    /// The candidate's record as the current reader reads it, when its original is local.
    /// The file's own materialization is re-checked immediately before the read, so the read
    /// never downloads one evicted since `locality` answered.
    @concurrent
    private static func read(
        _ candidate: MetadataRefreshCandidate,
        locality: @Sendable (MediaAssetID) async -> OriginalLocality
    ) async -> CandidateRead {
        let url = candidate.id.fileURL
        guard await locality(candidate.id) == .local, FileMaterialization.status(of: url) == .materialized else {
            return .notLocal
        }
        let result = MediaMetadataReader.read(url: url)
        guard !result.outcome.shouldRetry else { return .retry }
        MediaEnricher.logVideoExposure(result, id: candidate.id, path: .refresh)
        return .read(MetadataRefresh(
            id: candidate.id,
            metadata: MediaEnricher.map(result),
            enrichedKind: MediaEnricher.normalizedKind(result.format),
            enrichedFormat: MediaFormatToken.normalize(result.format),
            sourceSize: candidate.sourceSize,
            sourceMTimeSeconds: candidate.sourceMTimeSeconds
        ))
    }
}

/// What one refresh pass did, for its log line and its tests.
nonisolated struct MetadataRefreshSummary: Equatable, Sendable {
    var read = 0
    var written = 0
    /// Rows whose original is not local, or whose read the reader asked to retry.
    var skipped = 0
    /// Cloud-only rows that may complete a Live Photo or a shutter press, handed to enrichment
    /// to download.
    var downloadsRequested = 0
    var failed = false
}
