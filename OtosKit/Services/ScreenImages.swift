import CoreGraphics
import Foundation
import OSLog
import Synchronization

/// Screen images guide (ADR 0064)
///
/// The one owner of how a row on screen with no image to show gets one, fast: the window's
/// rows on screen arrive through `showVisible`, newest set wins, and each pass reads which of
/// them hold no thumbnail of any kind (`ScreenImagesSQL`).
///
/// - A row whose folder library's provider serves its own images of dataless files
///   (`ProviderImageSources`) and whose file is dataless now is asked of the provider
///   (`ProviderImaging`). The image is staged as source-provisional products
///   (`SourceProducts`) and applied: the grid paints it, and enrichment's rendering of the
///   original replaces it once the file is downloaded (ENR-008 still downloads every file).
/// - Every other such row, and one the provider has no image of, is the screen's download:
///   the materializer is told (`MaterializationCoordinator.showOnScreen`), and starts it ahead
///   of the backlog, past its caps (ENR-018). A row the provider is still being asked about is
///   not, so its download does not compete with the provider's image of it.
///
/// Late binding: each request that finishes frees a slot for the next row of the screen as it
/// is then. When the screen changes mid-pass, the pass issues nothing more from its list, lets
/// what it asked finish (half a second each, measured, and kept), and the next pass reads the
/// new screen. At most `window` requests are in flight, and at most `slowWindow` of kinds the
/// provider draws slowly (RAW and TIFF took 8–57 s), so they cannot fill the window.
///
/// Never a download by accident: a file is asked about only while it is dataless, whether or
/// not enrichment has its download queued (a queued download would otherwise leave the row
/// with neither image), and if it is local after the answer while no Otos transfer of it was
/// pending or running before or after, the provider downloaded it to answer. Its root is then
/// not asked again in this process, and the event is logged (`op=screenImages phase=materialized`).
///
/// Each ring of the doorbell is a request (`RequestCount`); a pass that read the catalog
/// answers the rings it took, and one whose read failed leaves them outstanding (ADR 0032).
actor ScreenImages: QuiescentOwner {
    /// Provider requests in flight at once: 32 at once answered within 2.2 s (research
    /// 2026-11-28), and a screen holds fewer rows than that missing an image at a time.
    static let window = 16
    /// Requests in flight at once for the kinds the provider draws slowly.
    static let slowWindow = 4

    let activity = OwnerActivity(owner: "screenImages")

    private let store: CatalogStore
    private let materializer: MaterializationCoordinator
    private let imaging: any ProviderImaging
    private let serves: @Sendable (LibraryRootPath) -> Bool
    private let status: @Sendable (URL) -> FileMaterializationStatus

    private nonisolated let visibleRows = Mutex<[MediaAssetID]>([])
    private nonisolated let requests = RequestCount()
    private var answered: UInt64 = 0
    private let doorbell: AsyncStream<Void>
    private nonisolated let ring: AsyncStream<Void>.Continuation
    private var loop: Task<Void, Never>?

    /// The stamp each row was asked of its provider at this process. A row is asked again only
    /// once its file changes: one the provider answered now holds an image, and one it had
    /// none of is the screen's download.
    private var asked: [MediaAssetID: Stamp] = [:]
    /// Rows the provider had no image of, or failed to answer, at their stamp: the screen's
    /// downloads while they stay on screen with no image.
    private var unanswerable: [MediaAssetID: Stamp] = [:]
    /// Roots whose provider downloaded a file to answer: never asked again in this process.
    private var downloadingRoots: Set<LibraryRootPath> = []
    private var inFlight = 0

    private struct Stamp: Equatable {
        let size: Int64
        let mtime: Int?
    }

    private enum Fetched: Sendable {
        /// The file was local when the pass reached it: enrichment renders it.
        case notAsked
        case made(EnrichmentResult, providerDownloaded: Bool, elapsedMs: Int)
        case none(elapsedMs: Int)
        case failed(String, elapsedMs: Int)
        case unstageable(String)
    }

    init(
        store: CatalogStore,
        materializer: MaterializationCoordinator,
        imaging: any ProviderImaging = QuickLookProviderImaging(),
        serves: @escaping @Sendable (LibraryRootPath) -> Bool = { ProviderImageSources.serves($0) },
        status: @escaping @Sendable (URL) -> FileMaterializationStatus = FileMaterialization.status(of:)
    ) {
        self.store = store
        self.materializer = materializer
        self.imaging = imaging
        self.serves = serves
        self.status = status
        (doorbell, ring) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// The rows on screen now, in screen order. Called from the window's viewport stream.
    nonisolated func showVisible(_ ids: [MediaAssetID]) {
        let changed = visibleRows.withLock { rows in
            defer { rows = ids }
            return rows != ids
        }
        if changed {
            requests.record()
            ring.yield()
        }
    }

    func start() {
        guard loop == nil else {
            return
        }
        loop = Task { [weak self] in
            await self?.run()
        }
    }

    /// Ends the loop after its current pass and waits for it.
    func shutdown() async {
        ring.finish()
        await loop?.value
        loop = nil
    }

    var holdsWork: Bool {
        requests.value != answered || inFlight > 0
    }

    var owedMark: OwnerMark {
        activity.requestMark
    }

    func ringIdle() {
        ring.yield()
    }

    private func run() async {
        for await _ in doorbell {
            guard !Task.isCancelled else {
                return
            }
            let taking = requests.value
            activity.beginPass()
            if await pass(taking: taking) {
                answered = max(answered, taking)
            }
            activity.endPass(covering: nil)
            settleQuiescence()
        }
    }

    /// One pass over the screen as it is now. False when the catalog could not be read: the
    /// rings it took stay outstanding.
    private func pass(taking: UInt64) async -> Bool {
        let screen = visibleRows.withLock { $0 }
        guard !screen.isEmpty, let directory = store.thumbnailDirectory else {
            await materializer.showOnScreen([])
            return true
        }
        let missing: [ScreenImageCandidate]
        do {
            missing = try await store.windowReads.screenImageCandidates(among: screen)
        } catch {
            OtosLog.thumbnails.errorOperation("screenImages", phase: "readFailed", fields: [
                "visible": "\(screen.count)", "error": String(describing: error),
            ])
            return false
        }
        activity.read(rows: missing.count)
        let order = Dictionary(screen.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let ordered = missing.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
        // The screen order is kept: what the materializer is told is the screen's rows that
        // need a download, in the order the screen shows them.
        let askable = ordered.filter(isAskable)
        await tellMaterializer(ordered)
        guard !askable.isEmpty else {
            return true
        }
        let started = ContinuousClock.now
        var made = 0
        var noImage = 0
        await withTaskGroup(of: (ScreenImageCandidate, Fetched).self) { group in
            var queue = askable[...]
            var slowRunning = 0
            func startNext() {
                while inFlight < Self.window, let index = queue.indices.first(where: { index in
                    !Self.drawsSlowly(queue[index]) || slowRunning < Self.slowWindow
                }) {
                    let candidate = queue.remove(at: index)
                    asked[candidate.id] = Stamp(size: candidate.byteSize, mtime: candidate.contentModifiedAtSeconds)
                    inFlight += 1
                    if Self.drawsSlowly(candidate) {
                        slowRunning += 1
                    }
                    let imaging = imaging
                    let status = status
                    let materializer = materializer
                    group.addTask {
                        await (candidate, Self.fetch(candidate, imaging: imaging, status: status, materializer: materializer, into: directory))
                    }
                }
            }
            startNext()
            for await (candidate, fetched) in group {
                inFlight -= 1
                if Self.drawsSlowly(candidate) {
                    slowRunning -= 1
                }
                switch await apply(fetched, for: candidate) {
                case .made: made += 1
                case .noImage: noImage += 1
                case .other: break
                }
                if requests.value != taking {
                    // The screen moved: the next pass reads it. What is in flight finishes.
                    queue.removeAll()
                }
                startNext()
            }
        }
        await tellMaterializer(ordered)
        OtosLog.thumbnails.noticeOperation("screenImages", phase: "passFinished", fields: [
            "visible": "\(screen.count)", "missing": "\(missing.count)", "asked": "\(askable.count)",
            "made": "\(made)", "noImage": "\(noImage)", "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: started))",
        ])
        return true
    }

    private func isAskable(_ candidate: ScreenImageCandidate) -> Bool {
        let root = candidate.id.libraryRootPath
        guard serves(root), !downloadingRoots.contains(root) else {
            return false
        }
        return asked[candidate.id] != Stamp(size: candidate.byteSize, mtime: candidate.contentModifiedAtSeconds)
    }

    /// The screen's downloads, in screen order: its rows with no image that no provider is
    /// asked about now, those it cannot ask, and those it had no image of.
    private func tellMaterializer(_ ordered: [ScreenImageCandidate]) async {
        let downloads = ordered.filter { candidate in
            let stamp = Stamp(size: candidate.byteSize, mtime: candidate.contentModifiedAtSeconds)
            if let unanswered = unanswerable[candidate.id], unanswered == stamp {
                return true
            }
            let root = candidate.id.libraryRootPath
            return !serves(root) || downloadingRoots.contains(root)
        }
        await materializer.showOnScreen(downloads.map(\.id))
    }

    private enum Applied {
        case made
        case noImage
        case other
    }

    private func apply(_ fetched: Fetched, for candidate: ScreenImageCandidate) async -> Applied {
        let fields = ["relativePath": candidate.id.relativePath.rawValue, "rootPath": candidate.id.libraryRootPath.rawValue]
        let stamp = Stamp(size: candidate.byteSize, mtime: candidate.contentModifiedAtSeconds)
        switch fetched {
        case .notAsked:
            asked[candidate.id] = nil
            return .other
        case let .made(result, providerDownloaded, elapsedMs):
            if providerDownloaded {
                downloadingRoots.insert(candidate.id.libraryRootPath)
                OtosLog.thumbnails.errorOperation("screenImages", phase: "materialized", fields: fields)
            }
            switch await store.applyEnrichmentBatch([result]) {
            case .applied:
                activity.wrote(1)
                OtosLog.thumbnails.debugOperation("screenImages", phase: "made", fields: fields.merging(
                    ["elapsedMs": "\(elapsedMs)"], uniquingKeysWith: { $1 }
                ))
                return .made
            case .writeFailed:
                asked[candidate.id] = nil
                OtosLog.thumbnails.errorOperation("screenImages", phase: "writeFailed", fields: fields)
                return .other
            }
        case let .none(elapsedMs):
            unanswerable[candidate.id] = stamp
            OtosLog.thumbnails.noticeOperation("screenImages", phase: "noImage", fields: fields.merging(
                ["elapsedMs": "\(elapsedMs)", "byteSize": "\(candidate.byteSize)"], uniquingKeysWith: { $1 }
            ))
            return .noImage
        case let .failed(error, elapsedMs):
            unanswerable[candidate.id] = stamp
            OtosLog.thumbnails.noticeOperation("screenImages", phase: "failed", fields: fields.merging(
                ["elapsedMs": "\(elapsedMs)", "error": error], uniquingKeysWith: { $1 }
            ))
            return .noImage
        case let .unstageable(error):
            unanswerable[candidate.id] = stamp
            OtosLog.thumbnails.errorOperation("screenImages", phase: "stageFailed", fields: fields.merging(
                ["error": error], uniquingKeysWith: { $1 }
            ))
            return .other
        }
    }

    /// RAW and TIFF: the kinds the provider took 8–57 s to draw (research 2026-11-28).
    private static func drawsSlowly(_ candidate: ScreenImageCandidate) -> Bool {
        let fileExtension = (candidate.id.relativePath.rawValue as NSString).pathExtension.lowercased()
        return candidate.kind == .raw || fileExtension == "tif" || fileExtension == "tiff"
    }

    /// Asks the provider for one file's image and stages it, off the actor.
    @concurrent
    private static func fetch(
        _ candidate: ScreenImageCandidate,
        imaging: any ProviderImaging,
        status: @Sendable (URL) -> FileMaterializationStatus,
        materializer: MaterializationCoordinator,
        into directory: URL
    ) async -> Fetched {
        let url = candidate.id.fileURL
        guard status(url) == .dataless else {
            return .notAsked
        }
        let fetchingBefore = await materializer.hasTransfer(for: candidate.id)
        let started = ContinuousClock.now
        let answer = await imaging.image(of: url)
        let elapsedMs = DiagnosticsTiming.milliseconds(since: started)
        switch answer {
        case let .image(image):
            let localNow = status(url) != .dataless
            let fetchingAfter = await materializer.hasTransfer(for: candidate.id)
            let providerDownloaded = localNow && !fetchingBefore && !fetchingAfter
            do {
                let result = try await SourceProducts.stage(
                    image,
                    for: candidate.id,
                    kind: candidate.kind,
                    byteSize: candidate.byteSize,
                    contentModifiedAtSeconds: candidate.contentModifiedAtSeconds,
                    in: directory
                )
                return .made(result, providerDownloaded: providerDownloaded, elapsedMs: elapsedMs)
            } catch {
                return .unstageable(String(describing: error))
            }
        case .none:
            return .none(elapsedMs: elapsedMs)
        case let .failed(error):
            return .failed(error, elapsedMs: elapsedMs)
        }
    }
}
