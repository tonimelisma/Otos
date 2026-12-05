import CoreGraphics
import Foundation
import ImageIO
@testable import OtosKit
import Synchronization
import Testing

/// ADR 0046 §5: an account's rows follow its server's sync stream. A scripted stream
/// stands in for the server: each pass hands out the next script, and every
/// acknowledgement is recorded with what the catalog held when it was sent.
@Suite(.testScope)
struct ImmichCatalogSyncTests {
    private static let server = URL(string: "https://photos.example.com")!

    /// A server whose passes are scripted. `failAfter` throws a transport error after that
    /// many lines of a pass, as a dropped connection would.
    /// A fact a test turns on while the code under test reads it.
    private final class Flag: Sendable {
        private let value = Mutex(false)

        var isSet: Bool {
            value.withLock { $0 }
        }

        func set() {
            value.withLock { $0 = true }
        }
    }

    private final class ScriptedServer: ImmichSyncSource, Sendable {
        private let passes: Mutex<[[ImmichSyncEvent]]>
        private let failures: Mutex<[Int?]>
        private let acked = Mutex<[[String]]>([])
        private let onAck: @Sendable ([String]) async -> Void
        private let previews: @Sendable (String) throws -> Data
        /// Awaited before each preview is answered, so a test holds the walk at one asset.
        private let previewHold: @Sendable (String) async throws -> Void
        private let previewRequests = Mutex<[String]>([])
        private let details: [String: ImmichAssetDetail]
        private let detailRequests = Mutex<[String]>([])
        private let fromZero = Mutex<[Bool]>([])

        init(
            _ passes: [[ImmichSyncEvent]],
            failAfter: [Int?] = [],
            onAck: @escaping @Sendable ([String]) async -> Void = { _ in },
            previews: @escaping @Sendable (String) throws -> Data = { _ in throw URLError(.badServerResponse) },
            previewHold: @escaping @Sendable (String) async throws -> Void = { _ in },
            details: [String: ImmichAssetDetail] = [:]
        ) {
            self.passes = Mutex(passes)
            failures = Mutex(failAfter)
            self.onAck = onAck
            self.previews = previews
            self.previewHold = previewHold
            self.details = details
        }

        var requestedDetails: [String] {
            detailRequests.withLock { $0 }
        }

        func asset(id: String) async throws -> ImmichAssetDetail {
            detailRequests.withLock { $0.append(id) }
            guard let detail = details[id] else {
                throw ImmichClientError.refused(status: 404)
            }
            return detail
        }

        var requestedPreviews: [String] {
            previewRequests.withLock { $0 }
        }

        func preview(assetID: String) async throws -> Data {
            previewRequests.withLock { $0.append(assetID) }
            try await previewHold(assetID)
            return try previews(assetID)
        }

        var acknowledgements: [[String]] {
            acked.withLock { $0 }
        }

        /// Whether each stream asked for was asked from zero, in order.
        var streamsFromZero: [Bool] {
            fromZero.withLock { $0 }
        }

        func events(fromZero: Bool) async throws -> any AsyncSequence<ImmichSyncEvent, any Error> {
            self.fromZero.withLock { $0.append(fromZero) }
            let lines = passes.withLock { $0.isEmpty ? [] : $0.removeFirst() }
            let failAfter = failures.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            return AsyncThrowingStream<ImmichSyncEvent, any Error> { continuation in
                for (index, line) in lines.enumerated() {
                    if let failAfter, index == failAfter {
                        continuation.finish(throwing: URLError(.networkConnectionLost))
                        return
                    }
                    continuation.yield(line)
                }
                continuation.finish()
            }
        }

        func acknowledge(_ acks: [String]) async throws {
            await onAck(acks)
            acked.withLock { $0.append(acks) }
        }
    }

    /// A server that keeps a cursor, as Immich does: a stream resumes after the newest line
    /// acknowledged, `fromZero` (`reset: true`) discards the cursor first, and a pending reset
    /// answers a plain stream with `SyncResetV1` until it is acknowledged
    /// (`docs/research/2026-11-13-immich-sync-reset.md`). `failAfter` drops each stream in
    /// turn after that many lines.
    private final class ResumingServer: ImmichSyncSource, Sendable {
        private struct State {
            var listing: [ImmichSyncEvent]
            var cursor = 0
            var pendingReset = false
            var failures: [Int?] = []
            var fromZero: [Bool] = []
        }

        private static let resetAck = "SyncResetV1|1"
        private let state: Mutex<State>

        init(_ listing: [ImmichSyncEvent]) {
            state = Mutex(State(listing: listing))
        }

        /// What the account holds from now on, and whether the server has lost the
        /// session's history; `failAfter` scripts the next streams' drops.
        func serve(_ listing: [ImmichSyncEvent], pendingReset: Bool, failAfter: [Int?] = []) {
            state.withLock {
                $0.listing = listing
                $0.pendingReset = pendingReset
                $0.failures = failAfter
            }
        }

        var streamsFromZero: [Bool] {
            state.withLock(\.fromZero)
        }

        func events(fromZero: Bool) async throws -> any AsyncSequence<ImmichSyncEvent, any Error> {
            let (lines, failAfter) = state.withLock { state in
                state.fromZero.append(fromZero)
                if fromZero {
                    state.cursor = 0
                    state.pendingReset = false
                }
                let failAfter = state.failures.isEmpty ? nil : state.failures.removeFirst()
                guard !state.pendingReset else {
                    return ([ImmichSyncEvent.reset(ack: Self.resetAck)], failAfter)
                }
                return (Array(state.listing[state.cursor...]) + [ImmichCatalogSyncTests.complete], failAfter)
            }
            return AsyncThrowingStream<ImmichSyncEvent, any Error> { continuation in
                for (index, line) in lines.enumerated() {
                    if let failAfter, index == failAfter {
                        continuation.finish(throwing: URLError(.networkConnectionLost))
                        return
                    }
                    continuation.yield(line)
                }
                continuation.finish()
            }
        }

        func acknowledge(_ acks: [String]) async throws {
            state.withLock { state in
                for ack in acks {
                    if ack == Self.resetAck {
                        state.cursor = 0
                        state.pendingReset = false
                    } else if let index = state.listing.firstIndex(where: { $0.ack == ack }) {
                        state.cursor = max(state.cursor, index + 1)
                    }
                }
            }
        }

        func preview(assetID _: String) async throws -> Data {
            throw URLError(.badServerResponse)
        }

        func asset(id _: String) async throws -> ImmichAssetDetail {
            throw ImmichClientError.refused(status: 404)
        }
    }

    private struct Fixture {
        let store: CatalogStore
        let rootPath: LibraryRootPath

        static func make() async throws -> Fixture {
            let staging = try makeTestDirectory()
            let store = makeTestStore(
                location: .inMemory, scanCadence: .milliseconds(10), stagingContainers: StagingContainers(base: staging)
            )
            try await store.start(scansSavedLibraries: false)
            let rootPath = try await store.addImmichAccount(
                server: ImmichCatalogSyncTests.server, userID: "user-1", displayName: "Family"
            )
            return Fixture(store: store, rootPath: rootPath)
        }

        func visible() async throws -> [String] {
            let ids = try await store.windowReads.orderedAssetIDs(
                for: CatalogQueryDescriptor(scope: .library(rootPath)), availableLibraryPaths: [rootPath]
            ).ids
            return ids.map(\.relativePath.rawValue).sorted()
        }

        func size(of path: String) async throws -> Int64? {
            let id = MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: path))
            return try await store.windowReads.mediaAssets(for: [id])[id]?.byteSize
        }
    }

    private static func asset(
        _ id: String,
        name: String = "IMG.JPG",
        type: ImmichAsset.AssetType = .image,
        visibility: ImmichAsset.Visibility = .timeline,
        trashed: Bool = false,
        modified: TimeInterval = 1_700_000_000,
        hasPreview: Bool = true,
        motion: String? = nil
    ) -> ImmichSyncEvent {
        .asset(ImmichAsset(
            id: id,
            originalFileName: name,
            type: type,
            visibility: visibility,
            deletedAt: trashed ? Date(timeIntervalSince1970: 1_700_000_500) : nil,
            fileCreatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            fileModifiedAt: Date(timeIntervalSince1970: modified),
            hasPreview: hasPreview,
            livePhotoVideoID: motion
        ), ack: "AssetV2|\(id)")
    }

    private static func exif(_ id: String, size: Int64) -> ImmichSyncEvent {
        .exif(assetID: id, fileSize: size, ack: "AssetExifV1|\(id)")
    }

    private static let complete = ImmichSyncEvent.complete(ack: "SyncCompleteV1|1")

    // Validates: APP-063
    @Test func aPassListsImagesAndVideosWithTheirSizesAndSkipsWhatIsNotOtosMedia() async throws {
        let fixture = try await Fixture.make()
        let server = ScriptedServer([[
            Self.asset("a", name: "IMG_1.JPG"),
            Self.asset("b", name: "CLIP.MOV", type: .video, visibility: .archive),
            Self.asset("c", name: "VOICE.M4A", type: .audio),
            Self.asset("d", name: "MOTION.MOV", type: .video, visibility: .hidden),
            Self.asset("e", name: "SECRET.JPG", visibility: .locked),
            Self.exif("a", size: 5_099_275),
            Self.exif("b", size: 2_414_759),
            Self.complete,
        ]])
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )

        #expect(await sync.pass() == .synced(listed: 2, deleted: 1, full: false))
        #expect(try await fixture.visible() == ["a/IMG_1.JPG", "b/CLIP.MOV"])
        #expect(try await fixture.size(of: "a/IMG_1.JPG") == 5_099_275)
        #expect(try await fixture.size(of: "b/CLIP.MOV") == 2_414_759)
        // The newest ack of each type, once, after the Store applied the batch.
        #expect(server.acknowledgements == [["AssetExifV1|b", "AssetV2|e", "SyncCompleteV1|1"]])
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    /// An asset Immich trashes is hidden and keeps its overlay; restoring it shows it with
    /// that overlay. A permanent deletion purges it.
    @Test func trashHidesAndKeepsOverlayAndAPermanentDeletionPurges() async throws {
        let fixture = try await Fixture.make()
        let server = ScriptedServer([
            [Self.asset("a"), Self.exif("a", size: 10), Self.complete],
            [Self.asset("a", trashed: true), Self.complete],
            [Self.asset("a"), Self.complete],
            [.assetDeleted(assetID: "a", ack: "AssetDeleteV1|a"), Self.complete],
        ])
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        let id = MediaAssetID(libraryRootPath: fixture.rootPath, relativePath: MediaRelativePath(rawValue: "a/IMG.JPG"))

        _ = await sync.pass()
        _ = try await fixture.store.setMediaChoices([id: .liked])
        _ = await sync.pass()
        #expect(try await fixture.visible().isEmpty)
        #expect(try await fixture.store.windowReads.mediaAssets(for: [id])[id]?.mediaChoice == .liked)

        _ = await sync.pass()
        #expect(try await fixture.visible() == ["a/IMG.JPG"])
        #expect(try await fixture.store.windowReads.mediaAssets(for: [id])[id]?.mediaChoice == .liked)
        // A line about the asset without its EXIF keeps the size the catalog holds.
        #expect(try await fixture.size(of: "a/IMG.JPG") == 10)

        #expect(await sync.pass() == .synced(listed: 0, deleted: 1, full: false))
        #expect(try await fixture.store.windowReads.mediaAssets(for: [id])[id] == nil)
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    @Test func aSizeReportedInALaterPassReachesItsRow() async throws {
        let fixture = try await Fixture.make()
        let server = ScriptedServer([
            [Self.asset("a"), Self.complete],
            [Self.exif("a", size: 42), Self.complete],
        ])
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        _ = await sync.pass()
        #expect(try await fixture.size(of: "a/IMG.JPG") == nil)
        _ = await sync.pass()
        #expect(try await fixture.size(of: "a/IMG.JPG") == 42)
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    /// A reset discards the cursor: the reset is acknowledged, the stream read again in
    /// full, and a row the full listing no longer names is purged.
    @Test func aResetResyncsInFullAndPurgesWhatItNoLongerLists() async throws {
        let fixture = try await Fixture.make()
        let server = ScriptedServer([
            [Self.asset("a"), Self.asset("b"), Self.complete],
            [.reset(ack: "SyncResetV1|1")],
            [Self.asset("a"), Self.complete],
        ])
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        _ = await sync.pass()
        #expect(try await fixture.visible() == ["a/IMG.JPG", "b/IMG.JPG"])

        #expect(await sync.pass() == .synced(listed: 1, deleted: 0, full: true))
        #expect(try await fixture.visible() == ["a/IMG.JPG"])
        #expect(server.acknowledgements.contains(["SyncResetV1|1"]))
        // The resync after the reset asked the server to read from zero.
        #expect(server.streamsFromZero == [false, false, true])
        #expect(try await fixture.store.backgroundReads.sourceResyncOwed(rootPath: fixture.rootPath) == nil)
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    /// The resync a reset owes outlives a stream that drops after some of its batches were
    /// acknowledged. The server resumes a plain stream after those batches, so the next pass
    /// asks it to read from zero again: only a stream that lists everything and reaches its
    /// end purges what it no longer lists, and never a row an acknowledged batch carried.
    @Test func aResyncThatDropsAfterAcknowledgingABatchIsReadFromZeroAgain() async throws {
        let fixture = try await Fixture.make()
        let kept = (0 ..< ImmichCatalogSync.batchSize).map { Self.asset("x\($0)") }
        let server = ResumingServer(kept + [Self.asset("gone")])
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        #expect(await sync.pass() == .synced(listed: ImmichCatalogSync.batchSize + 1, deleted: 0, full: false))

        // `gone` was deleted past the server's audit retention: the server lost the cursor's
        // history, and the resync drops after its first batch was applied and acknowledged.
        server.serve(kept + [Self.asset("late")], pendingReset: true, failAfter: [nil, ImmichCatalogSync.batchSize])
        #expect(await sync.pass() == .serverFailed(.unreachable(.networkConnectionLost)))
        #expect(try await fixture.store.backgroundReads.sourceResyncOwed(rootPath: fixture.rootPath) != nil)
        #expect(try await fixture.visible().contains("gone/IMG.JPG"))

        #expect(await sync.pass() == .synced(listed: ImmichCatalogSync.batchSize + 1, deleted: 0, full: true))
        let visible = try await fixture.visible()
        #expect(visible.count == ImmichCatalogSync.batchSize + 1)
        #expect(visible.contains("x0/IMG.JPG"))
        #expect(visible.contains("late/IMG.JPG"))
        #expect(!visible.contains("gone/IMG.JPG"))
        #expect(try await fixture.store.backgroundReads.sourceResyncOwed(rootPath: fixture.rootPath) == nil)
        #expect(server.streamsFromZero == [false, false, true, true])

        // Settled: the next pass resumes from the cursor.
        #expect(await sync.pass() == .synced(listed: 0, deleted: 0, full: false))
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    /// A resync settles only the request it started from: one recorded while it ran (a new
    /// session, another reset) stays owed after it completes.
    @Test func aResyncRequestedWhileOneRunsStaysOwed() async throws {
        let fixture = try await Fixture.make()
        let store = fixture.store
        let first = try #require(try await store.requestSourceResync(rootPath: fixture.rootPath))
        let scan = try await store.beginSourceListing(rootPath: fixture.rootPath)
        let second = try #require(try await store.requestSourceResync(rootPath: fixture.rootPath))
        try await store.completeSourceResync(scan: scan, observedPaths: [], settling: first)
        #expect(try await store.backgroundReads.sourceResyncOwed(rootPath: fixture.rootPath) == second)

        let next = try await store.beginSourceListing(rootPath: fixture.rootPath)
        try await store.completeSourceResync(scan: next, observedPaths: [], settling: second)
        #expect(try await store.backgroundReads.sourceResyncOwed(rootPath: fixture.rootPath) == nil)
        await store.shutdown()
    }

    // Validates: APP-063
    /// A root that cannot get a listing lease is not a teardown: the pass says so, and its
    /// owner tries again.
    @Test func aPassWithoutALeaseIsNotStopped() async throws {
        let fixture = try await Fixture.make()
        let sync = ImmichCatalogSync(
            rootPath: LibraryRootPath(rawValue: "/nowhere/"), source: ScriptedServer([[Self.complete]]),
            store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        #expect(await sync.pass() == .noLease)
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    /// What a stream applied stays, and every acknowledgement follows the Store's apply of its
    /// lines: a batch the connection dropped inside is never acknowledged, and the next pass
    /// replays it. A stream that ends before `SyncCompleteV1` was cut short, so the pass is not
    /// a sync and no one is told the catalog is current.
    @Test func aStreamThatEndsEarlyKeepsWhatItAppliedAndIsNoSync() async throws {
        do {
            let fixture = try await Fixture.make()
            let server = ScriptedServer([[Self.asset("a")]])
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )
            let reports = Mutex<[ImmichSyncReport]>([])
            let outcome = await sync.pass { report in reports.withLock { $0.append(report) } }
            #expect(outcome == .serverFailed(.malformedResponse))
            #expect(!reports.withLock { $0 }.contains(.listed))
            #expect(try await fixture.visible() == ["a/IMG.JPG"])
            await fixture.store.shutdown()
        }

        do {
            let fixture = try await Fixture.make()
            let store = fixture.store
            let rootPath = fixture.rootPath
            let heldAtAck = Mutex<[[String]]>([])
            var first = (0 ..< ImmichCatalogSync.batchSize).map { Self.asset("x\($0)") }
            first += [Self.asset("late")]
            let server = ScriptedServer(
                [first, [Self.asset("late"), Self.complete]],
                failAfter: [ImmichCatalogSync.batchSize],
                onAck: { _ in
                    let ids = await (try? store.windowReads.orderedAssetIDs(
                        for: CatalogQueryDescriptor(scope: .library(rootPath)), availableLibraryPaths: [rootPath]
                    ).ids) ?? []
                    heldAtAck.withLock { $0.append(ids.map(\.relativePath.rawValue)) }
                }
            )
            let sync = ImmichCatalogSync(
                rootPath: rootPath, source: server, store: store, volumeCapacity: ampleVolumeCapacity
            )

            #expect(await sync.pass() == .serverFailed(.unreachable(.networkConnectionLost)))
            #expect(server.acknowledgements.count == 1)
            #expect(heldAtAck.withLock { $0.first?.count } == ImmichCatalogSync.batchSize)
            #expect(try await !(fixture.visible().contains("late/IMG.JPG")))

            _ = await sync.pass()
            #expect(try await fixture.visible().contains("late/IMG.JPG"))
            await store.shutdown()
        }
    }

    // Validates: APP-064
    /// A pass reports that its server answered as soon as the first line of its stream is
    /// read, once, before any batch is applied and before the pass ends, so a first sync that
    /// takes minutes is online while it runs; a stream that fails before any line reports
    /// nothing. It reports its listing applied once the stream reaches its end and before any
    /// of the server's images is fetched; a pass whose stream fails reports no listing.
    @Test func aPassReportsItsServerAnsweredAndThenItsListingBeforeItsImages() async throws {
        do {
            let fixture = try await Fixture.make()
            let lines = (0 ..< ImmichCatalogSync.batchSize * 2 + 1).map { Self.asset("x\($0)") }
            let server = ScriptedServer([lines, lines], failAfter: [ImmichCatalogSync.batchSize * 2, 0])
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )
            let acksWhenAnswered = Mutex<[Int]>([])
            let record: @Sendable (ImmichSyncReport) async -> Void = { report in
                if report == .answered {
                    acksWhenAnswered.withLock { $0.append(server.acknowledgements.count) }
                }
            }

            let outcome = await sync.pass(onReport: record)
            #expect(outcome == .serverFailed(.unreachable(.networkConnectionLost)))
            #expect(acksWhenAnswered.withLock { $0 } == [0])

            _ = await sync.pass(onReport: record)
            #expect(acksWhenAnswered.withLock { $0 } == [0])
            await fixture.store.shutdown()
        }

        do {
            let fixture = try await FileFixture.make()
            let preview = try Self.jpeg(width: 300, height: 200)
            let server = ScriptedServer(
                [[Self.asset("a"), Self.exif("a", size: 1), Self.complete], [Self.asset("b"), Self.complete]],
                failAfter: [nil, 1],
                previews: { _ in preview }
            )
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )
            let previewsWhenListed = Mutex<[Int]>([])
            let record: @Sendable (ImmichSyncReport) async -> Void = { report in
                if report == .listed {
                    previewsWhenListed.withLock { $0.append(server.requestedPreviews.count) }
                }
            }

            #expect(await sync.pass(onReport: record) == .synced(listed: 1, deleted: 0, full: false))
            #expect(previewsWhenListed.withLock { $0 } == [0])
            #expect(server.requestedPreviews == ["a"])
            _ = await sync.pass(onReport: record)
            #expect(previewsWhenListed.withLock { $0 } == [0])
            await fixture.store.shutdown()
        }
    }

    // Validates: APP-096
    /// A pass says how far its listing is after each batch it applied, then how far its images
    /// are of the rows owed them when the fetch began: what the Activity row shows
    /// (`ImmichAccountStatus.SyncProgress`). The count the image fetch reports against is the
    /// rows its walk reads: exact, through the walk's own index.
    @Test func aPassReportsHowFarItsListingAndImagesAreOfTheRowsItsWalkReads() async throws {
        do {
            let fixture = try await FileFixture.make()
            let preview = try Self.jpeg(width: 300, height: 200)
            let unsized = (0 ..< ImmichCatalogSync.batchSize * 2 - 3).map { Self.asset("x\($0)") }
            let sized = [Self.asset("a"), Self.asset("b"), Self.exif("a", size: 1), Self.exif("b", size: 2)]
            let server = ScriptedServer([unsized + sized + [Self.complete]], previews: { _ in preview })
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )
            let progress = Mutex<[ImmichAccountStatus.SyncProgress]>([])
            let record: @Sendable (ImmichSyncReport) async -> Void = { report in
                if case let .progress(step) = report {
                    progress.withLock { $0.append(step) }
                }
            }

            let listed = ImmichCatalogSync.batchSize * 2 - 1
            #expect(await sync.pass(onReport: record) == .synced(listed: listed, deleted: 0, full: false))
            let steps = progress.withLock { $0 }
            let listing = steps.compactMap { step -> Int? in
                guard case let .listing(count) = step else { return nil }
                return count
            }
            // After each applied batch: the first batch's assets, rising, to all it listed.
            #expect(listing.first == ImmichCatalogSync.batchSize)
            #expect(listing == listing.sorted())
            #expect(listing.last == listed)
            #expect(Array(steps.drop {
                if case .listing = $0 {
                    true
                } else {
                    false
                }
            }) == [
                .images(done: 0, total: 2),
                .images(done: 2, total: 2),
            ])
            await fixture.store.shutdown()
        }

        do {
            let fixture = try await FileFixture.make()
            let server = ScriptedServer([[
                Self.asset("a"), Self.asset("b"), Self.asset("c"),
                Self.exif("a", size: 1), Self.exif("b", size: 2), Self.complete,
            ]])
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )
            // The server gives no previews, so the rows stay owed after the pass.
            _ = await sync.pass()
            let walked = try await fixture.store.backgroundReads.sourceProductCandidates(
                rootPath: fixture.rootPath, after: nil, limit: 100
            )
            let counted = try await fixture.store.backgroundReads.sourceProductsOwedCount(rootPath: fixture.rootPath)
            #expect(walked.count == 2)
            #expect(counted == walked.count)
            await fixture.store.shutdown()
        }
    }

    /// `run()` is the one loop: a request rings a pass, and passes never overlap.
    @Test func eachRequestedSyncRunsOnePass() async throws {
        let fixture = try await Fixture.make()
        let server = ScriptedServer([[Self.asset("a"), Self.complete], [Self.asset("b"), Self.complete]])
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        let loop = Task { await sync.run() }
        sync.requestSync()
        try await waitUntil { await (try? fixture.visible()) == ["a/IMG.JPG"] }
        sync.requestSync()
        try await waitUntil { await (try? fixture.visible()) == ["a/IMG.JPG", "b/IMG.JPG"] }
        sync.finish()
        await loop.value
        await fixture.store.shutdown()
    }

    @Test func aFileNameIsOnePathComponent() {
        #expect(ImmichCatalogSync.fileName("IMG_1.JPG", fallback: "id") == "IMG_1.JPG")
        #expect(ImmichCatalogSync.fileName("a/b.jpg", fallback: "id") == "a:b.jpg")
        #expect(ImmichCatalogSync.fileName("", fallback: "id") == "id")
        #expect(ImmichCatalogSync.fileName("..", fallback: "id") == "id")
    }

    // MARK: - Source products (ADR 0046 §7)

    /// A JPEG of `width` × `height`, as Immich's preview endpoint serves.
    private static func jpeg(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private struct FileFixture {
        let store: CatalogStore
        let rootPath: LibraryRootPath
        let directory: URL

        static func make() async throws -> FileFixture {
            let temp = try makeTestDirectory()
            let store = makeTestStore(location: .databaseFile(temp.appending(path: "Catalog.sqlite")), stagingContainers: StagingContainers(base: temp))
            try await store.start(scansSavedLibraries: false)
            let rootPath = try await store.addImmichAccount(
                server: ImmichCatalogSyncTests.server, userID: "user-1", displayName: "Family"
            )
            return try FileFixture(store: store, rootPath: rootPath, directory: #require(store.thumbnailDirectory))
        }

        func id(_ path: String) -> MediaAssetID {
            MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: path))
        }

        func image(_ name: String) -> DisplayImage? {
            ThumbnailStore.load(name, in: directory)
        }
    }

    // Validates: APP-065
    /// A pass fetches the server's preview once for each row owed one: a still gets the
    /// preview at the server's size and a thumbnail drawn from it, a video only the
    /// thumbnail. A file that changes is owed new ones; nothing else is asked for again.
    @Test func aPassFetchesTheServersPreviewForEveryRowOwedOne() async throws {
        let fixture = try await FileFixture.make()
        let preview = try Self.jpeg(width: 600, height: 400)
        let server = ScriptedServer(
            [
                [
                    Self.asset("a", name: "IMG_1.JPG"), Self.asset("v", name: "CLIP.MOV", type: .video),
                    Self.exif("a", size: 10), Self.exif("v", size: 20), Self.complete,
                ],
                [Self.complete],
                [Self.asset("a", name: "IMG_1.JPG", modified: 1_700_000_900), Self.complete],
            ],
            previews: { _ in preview }
        )
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )

        _ = await sync.pass()
        #expect(server.requestedPreviews.sorted() == ["a", "v"])
        let still = fixture.id("a/IMG_1.JPG")
        let video = fixture.id("v/CLIP.MOV")
        let assets = try await fixture.store.windowReads.mediaAssets(for: [still, video])
        #expect(assets[still]?.thumbnailPath == ThumbnailStore.relativeName(for: still))
        #expect(assets[video]?.thumbnailPath == ThumbnailStore.relativeName(for: video))
        // The server's size, not upscaled to Otos's 2560 px; the thumbnail Otos's 256 px.
        #expect(fixture.image(ThumbnailStore.previewRelativeName(for: still))?.width == 600)
        #expect(fixture.image(ThumbnailStore.relativeName(for: still))?.width == 256)
        #expect(fixture.image(ThumbnailStore.previewRelativeName(for: video)) == nil)
        // Not a rendering: the row still owes Otos's own.
        #expect(assets[still]?.renderedSourceSize == nil)

        _ = await sync.pass()
        #expect(server.requestedPreviews.count == 2)
        _ = await sync.pass()
        #expect(server.requestedPreviews.sorted() == ["a", "a", "v"])
        await fixture.store.shutdown()
    }

    // Validates: APP-065
    /// An edited still shows Otos's rendering, never the server's (ADR 0046 §7): once it
    /// has an edit, a changed file does not ask for the server's preview again, on this
    /// pass or any later one.
    @Test func anEditedStillIsNeverOwedTheServersPreview() async throws {
        let fixture = try await FileFixture.make()
        let preview = try Self.jpeg(width: 600, height: 400)
        let server = ScriptedServer(
            [
                [Self.asset("a", name: "IMG_1.JPG"), Self.exif("a", size: 10), Self.complete],
                [Self.asset("a", name: "IMG_1.JPG", modified: 1_700_000_900), Self.complete],
                [Self.complete],
            ],
            previews: { _ in preview }
        )
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        let still = fixture.id("a/IMG_1.JPG")

        _ = await sync.pass()
        #expect(server.requestedPreviews == ["a"])
        _ = try await fixture.store.setEditRecipe(EditRecipe(exposure: 1), for: still)

        _ = await sync.pass()
        _ = await sync.pass()
        #expect(server.requestedPreviews == ["a"])
        #expect(try await fixture.store.backgroundReads.sourceProductCandidates(rootPath: fixture.rootPath, after: nil, limit: 10)
            .isEmpty)
        await fixture.store.shutdown()
    }

    // Validates: ARC-018, APP-065
    /// A preview the server answers it does not have is skipped, not an end to the pass, and
    /// is not asked for again: not by the next pass, only once a later listing of the asset
    /// says the server has made its previews. A row the server holds no preview of gets no
    /// thumbnail coming, which an empty search counts: the write that records it announces the
    /// row's images. A refused session ends the pass, and a server failing now (a 5xx, a 429)
    /// keeps the previews it gave and leaves the failed one owed, never recorded absent.
    @Test func aPreviewTheServerDoesNotHaveIsAnnouncedAndNotAskedForAgain() async throws {
        do {
            let fixture = try await FileFixture.make()
            let server = ScriptedServer(
                [[Self.asset("a"), Self.exif("a", size: 1), Self.complete]],
                previews: { _ in throw ImmichClientError.refused(status: 404) }
            )
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )
            let changes = AsyncValueRecorder<CatalogStoreChange>()
            let stream = await fixture.store.changeNotifications()
            let recording = Task {
                for await change in stream {
                    await changes.append(change)
                }
            }
            defer { recording.cancel() }
            _ = await sync.pass()
            #expect(server.requestedPreviews == ["a"])
            let heard = await changes.waitForValues { $0.contains { $0.facts.contains(.images) } }
            #expect(heard.first { $0.facts.contains(.images) } == .changed([.images, .detail], rows: .rows([fixture.id("a/IMG.JPG")])))
            await fixture.store.shutdown()
        }

        do {
            let fixture = try await FileFixture.make()
            let preview = try Self.jpeg(width: 300, height: 200)
            let previewMade = Flag()
            let server = ScriptedServer(
                [
                    [Self.asset("a"), Self.asset("b"), Self.asset("c"), Self.exif("a", size: 1), Self.exif("b", size: 1),
                     Self.exif("c", size: 1), Self.complete],
                    [Self.complete],
                    [Self.asset("a"), Self.complete],
                ],
                previews: { id in
                    guard id != "a" || previewMade.isSet else {
                        throw ImmichClientError.refused(status: 404)
                    }
                    return preview
                }
            )
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )
            _ = await sync.pass()
            #expect(server.requestedPreviews.sorted() == ["a", "b", "c"])
            #expect(try await fixture.store.backgroundReads.sourceProductCandidates(rootPath: fixture.rootPath, after: nil, limit: 10)
                .isEmpty)

            _ = await sync.pass()
            #expect(server.requestedPreviews.sorted() == ["a", "b", "c"])

            previewMade.set()
            _ = await sync.pass()
            #expect(server.requestedPreviews.sorted() == ["a", "a", "b", "c"])
            #expect(try await fixture.store.backgroundReads.sourceProductCandidates(rootPath: fixture.rootPath, after: nil, limit: 10)
                .isEmpty)

            await fixture.store.shutdown()

            let signedOutFixture = try await FileFixture.make()
            let signedOut = ScriptedServer(
                [[Self.asset("d"), Self.exif("d", size: 1), Self.complete]],
                previews: { _ in throw ImmichClientError.unauthorized }
            )
            let refusedSession = ImmichCatalogSync(
                rootPath: signedOutFixture.rootPath, source: signedOut, store: signedOutFixture.store,
                volumeCapacity: ampleVolumeCapacity
            )
            _ = await refusedSession.pass()
            #expect(await refusedSession.fetchProducts() == .serverFailed(made: 0))
            #expect(try await signedOutFixture.store.backgroundReads.sourceProductCandidates(
                rootPath: signedOutFixture.rootPath, after: nil, limit: 10
            ).map(\.sourceItemID) == ["d"])
            await signedOutFixture.store.shutdown()

            // A server failing now (a 5xx, a 429) says nothing about the asset: the preview it
            // had already given is kept, and the failed one stays owed, never recorded absent.
            for status in [429, 500, 503] {
                let failingFixture = try await FileFixture.make()
                let failing = ScriptedServer(
                    [[Self.asset("e"), Self.asset("f"), Self.exif("e", size: 1), Self.exif("f", size: 1), Self.complete]],
                    previews: { id in
                        guard id == "e" else {
                            throw ImmichClientError.refused(status: status)
                        }
                        return preview
                    }
                )
                let failingSync = ImmichCatalogSync(
                    rootPath: failingFixture.rootPath, source: failing, store: failingFixture.store,
                    volumeCapacity: ampleVolumeCapacity
                )
                _ = await failingSync.pass()
                #expect(try await failingFixture.store.backgroundReads.sourceProductCandidates(
                    rootPath: failingFixture.rootPath, after: nil, limit: 10
                ).map(\.sourceItemID) == ["f"])
                #expect(await failingSync.fetchProducts() == .serverFailed(made: 0))
                await failingFixture.store.shutdown()
            }
        }
    }

    // Validates: APP-065
    /// An asset the server lists without a thumbhash has no previews yet, and a Live
    /// Photo's motion part never has any (Immich makes none for a hidden asset): neither is
    /// asked for its images, so a pass asks for only the still's.
    @Test func anAssetListedWithoutPreviewsIsNotAskedForThem() async throws {
        let fixture = try await FileFixture.make()
        let preview = try Self.jpeg(width: 300, height: 200)
        let server = ScriptedServer(
            [[
                Self.motion("m"), Self.exif("m", size: 2000),
                Self.asset("s", motion: "m"), Self.exif("s", size: 1000),
                Self.asset("n", hasPreview: false), Self.exif("n", size: 1),
                Self.complete,
            ]],
            previews: { _ in preview }
        )
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        _ = await sync.pass()
        #expect(server.requestedPreviews == ["s"])
        #expect(try await fixture.store.backgroundReads.sourceProductCandidates(rootPath: fixture.rootPath, after: nil, limit: 10)
            .isEmpty)
        await fixture.store.shutdown()
    }

    // Validates: APP-065
    /// A preview that is no image is skipped and asked for again next pass; a server that
    /// stops answering ends the product pass, and the rest stay owed.
    @Test func productsTheServerCannotGiveStayOwed() async throws {
        let fixture = try await FileFixture.make()
        let preview = try Self.jpeg(width: 300, height: 200)
        let server = ScriptedServer(
            [[Self.asset("a"), Self.asset("b"), Self.asset("c"), Self.exif("a", size: 1), Self.exif("b", size: 1),
              Self.exif("c", size: 1), Self.complete]],
            previews: { id in
                switch id {
                case "a": Data("not an image".utf8)
                case "b": preview
                default: throw URLError(.networkConnectionLost)
                }
            }
        )
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        _ = await sync.pass()
        #expect(await sync.fetchProducts() == .serverFailed(made: 0))
        let owed = try await fixture.store.backgroundReads.sourceProductCandidates(rootPath: fixture.rootPath, after: nil, limit: 10)
        #expect(owed.map(\.sourceItemID) == ["a", "c"])
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    /// A folder listed in full purges the rows inside it that the batch does not list, and
    /// never a sibling: not one whose name sorts inside the folder's range (`a-b`, `a.jpg`),
    /// nor one after it (`a2`).
    @Test func aCompleteFolderPurgesOnlyTheRowsInsideIt() async throws {
        let fixture = try await FileFixture.make()
        let store = fixture.store
        func item(_ path: String) -> SourceListedItem {
            SourceListedItem(
                file: ScannedMediaFile(
                    relativePath: MediaRelativePath(rawValue: path),
                    name: MediaRelativePath(rawValue: path).fileName,
                    contentTypeIdentifier: "public.jpeg",
                    byteSize: 10,
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                    contentModifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
                ),
                sourceItemID: path,
                isInSourceTrash: false,
                sourceHasProducts: true
            )
        }
        let paths = ["a-b/IMG.JPG", "a.jpg", "a/IMG.JPG", "a/IMG.MOV", "a/sub/IMG.JPG", "a2/IMG.JPG"]
        let scan = try await store.beginSourceListing(rootPath: fixture.rootPath)
        try await store.applySourceListingChanges(SourceListingChanges(listed: paths.map(item)), scan: scan)
        try await store.applySourceListingChanges(
            SourceListingChanges(listed: [item("a/IMG.JPG")], completeFolders: ["a"]), scan: scan
        )
        await store.endSourceListing(scan: scan)

        let ids = paths.map(fixture.id)
        let kept = try await store.windowReads.mediaAssets(for: ids).keys.map(\.relativePath.rawValue).sorted()
        #expect(kept == ["a-b/IMG.JPG", "a.jpg", "a/IMG.JPG", "a2/IMG.JPG"])
        await store.shutdown()
    }

    // Validates: ARC-018
    /// A batch that only adds rows is announced as added, which the owners of derived facts
    /// do not read; a batch that changes, hides or deletes a row the catalog holds is a
    /// catalog change everyone hears.
    @Test func aBatchOfNewRowsIsAnnouncedAsAddedAndAChangeToAHeldRowIsNot() async throws {
        let fixture = try await FileFixture.make()
        let store = fixture.store
        func item(_ id: String, size: Int64 = 10, hidden: Bool = false) -> SourceListedItem {
            SourceListedItem(
                file: ScannedMediaFile(
                    relativePath: MediaRelativePath(rawValue: "\(id)/IMG.JPG"),
                    name: "IMG.JPG",
                    contentTypeIdentifier: "public.jpeg",
                    byteSize: size,
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                    contentModifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
                ),
                sourceItemID: id,
                isInSourceTrash: hidden,
                sourceHasProducts: true
            )
        }
        let changes = AsyncValueRecorder<CatalogStoreChange>()
        let stream = await store.changeNotifications()
        let recording = Task {
            for await change in stream {
                await changes.append(change)
            }
        }
        defer { recording.cancel() }
        let scan = try await store.beginSourceListing(rootPath: fixture.rootPath)
        // The lease announces itself; each batch after it is one change of its own.
        #expect(await changes.waitForValues { $0.count == 1 } == [.changed(.membership, rows: .none)])
        /// The changes one batch sends, `count` of them, sent in one step.
        func apply(_ batch: SourceListingChanges, sending count: Int = 1) async throws -> [CatalogStoreChange] {
            let before = await changes.count()
            try await store.applySourceListingChanges(batch, scan: scan)
            return await Array(changes.waitForValues { $0.count >= before + count }.dropFirst(before))
        }

        #expect(try await apply(SourceListingChanges(listed: [item("a"), item("b", hidden: true)])) == [.assetsAdded])
        /// A change names the kinds it wrote and the held rows it changed, and only a size
        /// reported by source item cannot name its rows (`CatalogChangedRows`).
        func row(_ id: String) -> MediaAssetID {
            MediaAssetID(libraryRootPath: fixture.rootPath, relativePath: MediaRelativePath(rawValue: "\(id)/IMG.JPG"))
        }
        #expect(try await apply(SourceListingChanges(listed: [item("a", size: 20), item("c")]), sending: 2) == [
            .assetsAdded, .changed(.fileFacts, rows: .rows([row("a")])),
        ])
        #expect(try await apply(SourceListingChanges(listed: [item("c", hidden: true)])) == [.changed(.presence, rows: .rows([row("c")]))])
        #expect(try await apply(SourceListingChanges(sizesBySourceItem: ["b": 30])) == [.changed([.membership, .copies, .choices, .detail])])
        #expect(try await apply(SourceListingChanges(deletedSourceItems: ["a"])) == [.changed(.presence, rows: .rows([row("a")]))])
        await store.endSourceListing(scan: scan)
        await store.shutdown()
    }

    // Validates: ARC-018
    /// A new row that comes with a digest another copy holds is a new copy: its batch is
    /// announced as added and as a change of which files are copies, naming that row, so
    /// Duplicates and People hear it without waiting for its metadata. A new row whose digest
    /// no other copy holds is only added.
    @Test func aNewRowWithADigestAnotherCopyHoldsIsAnnouncedAsACopy() async throws {
        let fixture = try await FileFixture.make()
        let store = fixture.store
        let digest = try #require(ContentDigest(bytes: Array(repeating: 7, count: ContentDigest.byteCount)))
        func item(_ id: String) -> SourceListedItem {
            var listed = SourceListedItem(
                file: ScannedMediaFile(
                    relativePath: MediaRelativePath(rawValue: "\(id)/IMG.JPG"),
                    name: "IMG.JPG",
                    contentTypeIdentifier: "public.jpeg",
                    byteSize: 10,
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                    contentModifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
                ),
                sourceItemID: id,
                isInSourceTrash: false,
                sourceHasProducts: true
            )
            listed.sourceDigest = digest
            return listed
        }
        let changes = AsyncValueRecorder<CatalogStoreChange>()
        let stream = await store.changeNotifications()
        let recording = Task {
            for await change in stream {
                await changes.append(change)
            }
        }
        defer { recording.cancel() }
        let scan = try await store.beginSourceListing(rootPath: fixture.rootPath)
        _ = await changes.waitForValues { $0.count == 1 }

        try await store.applySourceListingChanges(SourceListingChanges(listed: [item("a")]), scan: scan)
        #expect(await changes.waitForValues { $0.count == 2 }.last == .assetsAdded)

        try await store.applySourceListingChanges(SourceListingChanges(listed: [item("b")]), scan: scan)
        let copy = MediaAssetID(libraryRootPath: fixture.rootPath, relativePath: MediaRelativePath(rawValue: "b/IMG.JPG"))
        let announced = await changes.waitForValues { $0.count == 4 }
        #expect(Array(announced.suffix(2)) == [.assetsAdded, .changed([.detail, .copies], rows: .rows([copy]))])
        await store.endSourceListing(scan: scan)
        await store.shutdown()
    }

    // Validates: ARC-018
    /// A deleted still names the Live Photo movie it leaves, whose pairing the deletion moved:
    /// an owner keeping a memory per asset cannot find it from a row that is gone, and the
    /// movie, no longer a paired motion, is owed what a photo is.
    @Test func aDeletedStillNamesTheMovieItLeaves() async throws {
        let fixture = try await FileFixture.make()
        let store = fixture.store
        func item(_ path: String, id: String) -> SourceListedItem {
            SourceListedItem(
                file: ScannedMediaFile(
                    relativePath: MediaRelativePath(rawValue: path),
                    name: MediaRelativePath(rawValue: path).fileName,
                    contentTypeIdentifier: path.hasSuffix("MOV") ? "com.apple.quicktime-movie" : "public.heic",
                    byteSize: 10,
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                    contentModifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
                ),
                sourceItemID: id,
                isInSourceTrash: false,
                sourceHasProducts: true
            )
        }
        let scan = try await store.beginSourceListing(rootPath: fixture.rootPath)
        try await store.applySourceListingChanges(
            SourceListingChanges(listed: [item("a/IMG_1.HEIC", id: "still"), item("a/IMG_1.MOV", id: "movie")]), scan: scan
        )
        let still = fixture.id("a/IMG_1.HEIC"), movie = fixture.id("a/IMG_1.MOV")
        for (id, kind) in [(still, MediaKind.image), (movie, MediaKind.video)] {
            let asset = try #require(try await catalogStoreTestState(store).testAssets.first { $0.id == id })
            let outcome = await store.applyEnrichmentBatch([EnrichmentResult(
                id: id, metadata: AssetMetadata(contentIdentifier: "66E9019A-9CAF-4603-A6C3-2F22030B7C65"), enrichedKind: kind,
                thumbnailPath: nil, sourceSize: asset.byteSize, sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt),
                contentHash: .empty
            )])
            try #require(outcome == .applied(count: 1))
        }
        #expect(try await store.windowReads.livePhotoMotion(of: still) == movie)

        let changes = AsyncValueRecorder<CatalogStoreChange>()
        let stream = await store.changeNotifications()
        let recording = Task {
            for await change in stream {
                await changes.append(change)
            }
        }
        defer { recording.cancel() }
        try await store.applySourceListingChanges(SourceListingChanges(deletedSourceItems: ["still"]), scan: scan)
        #expect(await changes.waitForValues { !$0.isEmpty }.first == .changed(.presence, rows: .rows([still, movie])))
        await store.endSourceListing(scan: scan)
        await store.shutdown()
    }

    // MARK: - Live Photos (ADR 0046 §2)

    private static func motion(_ id: String, name: String = "IMG_1.MOV") -> ImmichSyncEvent {
        asset(id, name: name, type: .video, visibility: .hidden, hasPreview: false)
    }

    private static func detail(_ id: String, name: String = "IMG_1.MOV", size: Int64) -> ImmichAssetDetail {
        ImmichAssetDetail(
            id: id, originalFileName: name, type: .video,
            fileCreatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            fileModifiedAt: Date(timeIntervalSince1970: 1_700_000_000),
            fileSize: size,
            hasPreview: false
        )
    }

    // Validates: APP-063
    /// A Live Photo's motion part is listed in its still's folder under its own name, with its
    /// own size: the still's size never lands on it, nor its size on the still. Its own line
    /// from earlier in the pass lists it when its still arrives, with no request to the server,
    /// even before its size is known; with no size and, a hidden asset, none of the server's
    /// images, its source hides it until the size reaches its row by its own ID. Its own line
    /// arriving without its still's refreshes the row it already has: its modification time
    /// and size, in its still's folder, hidden as the still is.
    @Test func aMotionPartIsListedAndRefreshedInItsStillsFolderFromItsOwnLine() async throws {
        do {
            let fixture = try await Fixture.make()
            let server = ScriptedServer([[
                Self.motion("m"),
                Self.exif("m", size: 2000),
                Self.asset("s", name: "IMG_1.HEIC", motion: "m"),
                Self.exif("s", size: 1000),
                Self.complete,
            ]])
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )

            #expect(await sync.pass() == .synced(listed: 2, deleted: 0, full: false))
            #expect(try await fixture.visible() == ["s/IMG_1.HEIC", "s/IMG_1.MOV"])
            #expect(try await fixture.size(of: "s/IMG_1.HEIC") == 1000)
            #expect(try await fixture.size(of: "s/IMG_1.MOV") == 2000)
            #expect(server.requestedDetails.isEmpty)
            let motionRow = MediaAssetID(libraryRootPath: fixture.rootPath, relativePath: MediaRelativePath(rawValue: "s/IMG_1.MOV"))
            #expect(try await fixture.store.backgroundReads.sourceItemID(for: motionRow) == "m")
            await fixture.store.shutdown()
        }

        do {
            let fixture = try await Fixture.make()
            let server = ScriptedServer([
                [Self.motion("m"), Self.asset("s", name: "IMG_1.HEIC", motion: "m"), Self.complete],
                [Self.exif("m", size: 2000), Self.complete],
            ])
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )

            _ = await sync.pass()
            #expect(try await fixture.visible() == ["s/IMG_1.HEIC"])
            #expect(server.requestedDetails.isEmpty)
            #expect(try await fixture.size(of: "s/IMG_1.MOV") == nil)
            _ = await sync.pass()
            #expect(try await fixture.size(of: "s/IMG_1.MOV") == 2000)
            #expect(try await fixture.visible() == ["s/IMG_1.HEIC", "s/IMG_1.MOV"])
            await fixture.store.shutdown()
        }

        do {
            let fixture = try await Fixture.make()
            let server = ScriptedServer([
                [Self.motion("m"), Self.exif("m", size: 2), Self.asset("s", name: "IMG_1.HEIC", trashed: true, motion: "m"),
                 Self.complete],
                [Self.asset("m", name: "IMG_1.MOV", type: .video, visibility: .hidden, modified: 1_700_000_900),
                 Self.exif("m", size: 3), Self.complete],
            ])
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )

            _ = await sync.pass()
            _ = await sync.pass()
            let motion = MediaAssetID(libraryRootPath: fixture.rootPath, relativePath: MediaRelativePath(rawValue: "s/IMG_1.MOV"))
            let row = try #require(try await fixture.store.windowReads.mediaAssets(for: [motion])[motion])
            #expect(row.byteSize == 3)
            #expect(row.contentModifiedAt == Date(timeIntervalSince1970: 1_700_000_900))
            #expect(try await fixture.store.backgroundReads.sourceItemRows(["m"], in: fixture.rootPath)["m"]?.isInSourceTrash == true)
            #expect(server.requestedDetails.isEmpty)
            await fixture.store.shutdown()
        }
    }

    // Validates: APP-063
    /// A still whose motion part's own lines were acknowledged in an earlier pass lists it
    /// from the server's facts. A later size for the motion reaches its row by its own ID.
    /// A still that no longer links it takes it out; deleting the still takes the rest.
    @Test func aStillListsAMotionPartFromAnEarlierPassAndDropsItWhenUnlinked() async throws {
        let fixture = try await Fixture.make()
        let server = ScriptedServer(
            [
                [Self.motion("m"), Self.exif("m", size: 2000), Self.complete],
                [Self.asset("s", name: "IMG_1.HEIC", motion: "m"), Self.exif("s", size: 1000), Self.complete],
                [Self.exif("m", size: 2500), Self.complete],
                [Self.asset("s", name: "IMG_1.HEIC"), Self.complete],
                [.assetDeleted(assetID: "s", ack: "AssetDeleteV1|s"), Self.complete],
            ],
            details: ["m": Self.detail("m", size: 2000)]
        )
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )

        _ = await sync.pass()
        #expect(try await fixture.visible().isEmpty)
        _ = await sync.pass()
        #expect(try await fixture.visible() == ["s/IMG_1.HEIC", "s/IMG_1.MOV"])
        #expect(server.requestedDetails == ["m"])
        #expect(try await fixture.size(of: "s/IMG_1.MOV") == 2000)
        _ = await sync.pass()
        #expect(try await fixture.size(of: "s/IMG_1.MOV") == 2500)
        #expect(try await fixture.size(of: "s/IMG_1.HEIC") == 1000)
        _ = await sync.pass()
        #expect(try await fixture.visible() == ["s/IMG_1.HEIC"])
        _ = await sync.pass()
        #expect(try await fixture.visible().isEmpty)
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    /// A trashed still hides its motion part with it; a motion part deleted on its own
    /// leaves the still.
    @Test func aMotionPartFollowsItsStillIntoTheTrashAndGoesAloneWhenDeletedAlone() async throws {
        let fixture = try await Fixture.make()
        let server = ScriptedServer([
            [Self.motion("m"), Self.exif("m", size: 2), Self.asset("s", name: "IMG_1.HEIC", motion: "m"), Self.complete],
            [Self.asset("s", name: "IMG_1.HEIC", trashed: true, motion: "m"), Self.complete],
            [Self.asset("s", name: "IMG_1.HEIC", motion: "m"), Self.complete],
            [.assetDeleted(assetID: "m", ack: "AssetDeleteV1|m"), Self.complete],
        ], details: ["m": Self.detail("m", size: 2)])
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )

        _ = await sync.pass()
        _ = await sync.pass()
        #expect(try await fixture.visible().isEmpty)
        _ = await sync.pass()
        #expect(try await fixture.visible() == ["s/IMG_1.HEIC", "s/IMG_1.MOV"])
        _ = await sync.pass()
        #expect(try await fixture.visible() == ["s/IMG_1.HEIC"])
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    /// A video listed on its own that becomes a Live Photo's motion part leaves its own
    /// folder: its `hidden` line removes the row it had there, whether the still comes in
    /// a later pass or the line follows the timeline line in the same batch, and the motion
    /// part is then one row, in its still's folder.
    @Test func aVideoThatBecomesAMotionPartLeavesItsOwnFolder() async throws {
        let fixture = try await Fixture.make()
        let server = ScriptedServer(
            [
                [Self.asset("m", name: "IMG_1.MOV", type: .video), Self.exif("m", size: 2), Self.complete],
                [Self.motion("m"), Self.complete],
                [Self.asset("s", name: "IMG_1.HEIC", motion: "m"), Self.complete],
                [Self.asset("v", name: "CLIP.MOV", type: .video), Self.motion("v", name: "CLIP.MOV"), Self.complete],
            ],
            details: ["m": Self.detail("m", size: 2)]
        )
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )

        _ = await sync.pass()
        #expect(try await fixture.visible() == ["m/IMG_1.MOV"])
        _ = await sync.pass()
        #expect(try await fixture.visible().isEmpty)
        _ = await sync.pass()
        #expect(try await fixture.visible() == ["s/IMG_1.HEIC", "s/IMG_1.MOV"])
        let rows = try await fixture.store.backgroundReads.sourceItemRows(["m"], in: fixture.rootPath)
        #expect(rows["m"]?.relativePath.rawValue == "s/IMG_1.MOV")

        _ = await sync.pass()
        #expect(try await fixture.visible() == ["s/IMG_1.HEIC", "s/IMG_1.MOV"])
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    /// A motion part the server refuses to describe never holds back the pass: its still is
    /// listed, the batch acknowledged, and a motion row the still's folder already has keeps
    /// its overlay. A server failure still fails the pass.
    @Test func aRefusedMotionPartLeavesItsStillListed() async throws {
        let fixture = try await Fixture.make()
        let server = ScriptedServer([
            [Self.asset("s", name: "IMG_1.HEIC", motion: "gone"), Self.complete],
        ])
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        #expect(await sync.pass() == .synced(listed: 1, deleted: 0, full: false))
        #expect(try await fixture.visible() == ["s/IMG_1.HEIC"])
        #expect(server.requestedDetails == ["gone"])
        #expect(server.acknowledgements == [["AssetV2|s", "SyncCompleteV1|1"]])
        await fixture.store.shutdown()

        let heldFixture = try await Fixture.make()
        let held = ScriptedServer([
            [Self.motion("m"), Self.asset("s", name: "IMG_1.HEIC", motion: "m"), Self.complete],
            [Self.asset("s", name: "IMG_1.HEIC", modified: 1_700_000_900, motion: "m"), Self.complete],
        ])
        let heldSync = ImmichCatalogSync(
            rootPath: heldFixture.rootPath, source: held, store: heldFixture.store, volumeCapacity: ampleVolumeCapacity
        )
        _ = await heldSync.pass()
        let motion = MediaAssetID(
            libraryRootPath: heldFixture.rootPath, relativePath: MediaRelativePath(rawValue: "s/IMG_1.MOV")
        )
        _ = try await heldFixture.store.setMediaChoices([motion: .liked])
        #expect(await heldSync.pass() == .synced(listed: 1, deleted: 0, full: false))
        #expect(try await heldFixture.store.windowReads.mediaAssets(for: [motion])[motion]?.mediaChoice == .liked)
        await heldFixture.store.shutdown()
    }
}

// MARK: - The rows on screen first

extension ImmichCatalogSyncTests {
    // Validates: APP-065
    /// The rows on screen get the server's images ahead of the walk: for a burst listed after
    /// the last pass whose walk has not reached it, the rows on screen get theirs at once, in
    /// the screen's order, and no other row's is asked for. The loop for the rows on screen
    /// fetches as soon as they are shown, with no pass running.
    @Test func theRowsOnScreenGetTheServersImagesAtOnceAheadOfTheWalk() async throws {
        do {
            let fixture = try await FileFixture.make()
            let preview = try Self.jpeg(width: 300, height: 200)
            let serves = Flag()
            let server = ScriptedServer(
                [[Self.asset("a"), Self.asset("b"), Self.asset("c"), Self.exif("a", size: 1), Self.exif("b", size: 1),
                  Self.exif("c", size: 1), Self.complete]],
                previews: { _ in
                    guard serves.isSet else {
                        throw URLError(.networkConnectionLost)
                    }
                    return preview
                }
            )
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )
            // The pass lists all three; its walk stops at the first preview the server fails.
            _ = await sync.pass()
            serves.set()
            let requestedBefore = server.requestedPreviews.count

            let onScreen = [fixture.id("c/IMG.JPG"), fixture.id("b/IMG.JPG")]
            let outcome = await sync.fetchVisibleProducts(onScreen)

            #expect(outcome == .finished(made: 2, unreadable: 0))
            #expect(Array(server.requestedPreviews.dropFirst(requestedBefore)) == ["c", "b"])
            let assets = try await fixture.store.windowReads.mediaAssets(for: onScreen + [fixture.id("a/IMG.JPG")])
            #expect(onScreen.allSatisfy { assets[$0]?.thumbnailPath != nil })
            #expect(assets[fixture.id("a/IMG.JPG")]?.thumbnailPath == nil, "a row off screen waits for the walk")
            await fixture.store.shutdown()
        }

        do {
            let fixture = try await FileFixture.make()
            let preview = try Self.jpeg(width: 300, height: 200)
            let serves = Flag()
            let server = ScriptedServer(
                [[Self.asset("a"), Self.exif("a", size: 1), Self.complete]],
                previews: { _ in
                    guard serves.isSet else {
                        throw URLError(.networkConnectionLost)
                    }
                    return preview
                }
            )
            let sync = ImmichCatalogSync(
                rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
            )
            _ = await sync.pass()
            serves.set()
            let loop = Task { await sync.runVisible() }
            let row = fixture.id("a/IMG.JPG")

            sync.showVisible([row])
            try await waitUntil { try await fixture.store.windowReads.mediaAssets(for: [row])[row]?.thumbnailPath != nil }
            #expect(server.requestedPreviews == ["a", "a"], "the pass's failed ask, then the screen's")

            sync.finish()
            await loop.value
            await fixture.store.shutdown()
        }
    }
}

// MARK: - A failed pass answers nothing (ADR 0032 rule 4)

extension ImmichCatalogSyncTests {
    // Validates: APP-063
    /// A pass whose server did not answer leaves its request owed: the account never reads as
    /// caught up on a sync it did not make. The next pass that syncs answers it.
    @Test func aPassTheServerFailedLeavesItsRequestOwedUntilOneSyncs() async throws {
        let fixture = try await Fixture.make()
        let server = ScriptedServer([[Self.asset("a"), Self.complete], [Self.asset("a"), Self.complete]], failAfter: [0])
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        let (ended, endedSink) = AsyncStream.makeStream(of: ImmichSyncPassOutcome.self)
        let loop = Task {
            await sync.run { report in
                if case let .ended(outcome) = report {
                    endedSink.yield(outcome)
                }
            }
        }
        var outcomes = ended.makeAsyncIterator()

        sync.requestSync()
        let failed = await outcomes.next()
        guard case .serverFailed = failed else {
            Issue.record("expected the first pass to fail at its server, got \(String(describing: failed))")
            return
        }
        // Reported after the pass ended: nothing runs, and the request is still owed.
        #expect(await sync.status.runningPasses == 0)
        #expect(await sync.holdsWork, "a failed pass answers nothing")
        #expect(await sync.quiescence == nil)

        sync.requestSync()
        #expect(await outcomes.next() == .synced(listed: 1, deleted: 0, full: false))
        // The pass that synced rang the walk before it ended; once that walk ends, nothing is owed.
        _ = try await sync.untilQuiescent()
        #expect(await sync.holdsWork == false)

        sync.finish()
        await loop.value
        endedSink.finish()
        await fixture.store.shutdown()
    }

    // Validates: APP-063
    /// A fetch of the rows on screen that the server failed answers nothing either: the sync
    /// keeps owing it, and the walk the next pass rings, which fetches those rows' images, answers it.
    @Test func aFailedFetchOfTheRowsOnScreenStaysOwedUntilAWalkFetchesThem() async throws {
        let fixture = try await FileFixture.make()
        let preview = try Self.jpeg(width: 300, height: 200)
        let serves = Flag()
        let server = ScriptedServer(
            [[Self.asset("a"), Self.exif("a", size: 1), Self.complete], [Self.complete]],
            previews: { _ in
                guard serves.isSet else {
                    throw URLError(.networkConnectionLost)
                }
                return preview
            }
        )
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity
        )
        // The pass lists the row; its walk stops at the preview the server fails.
        _ = await sync.pass()
        let visibleLoops = [Task { await sync.runVisible() }, Task { await sync.runOriginalsOnScreen() }]
        let row = fixture.id("a/IMG.JPG")

        sync.showVisible([row])
        // The screen's fetch asked for the preview and ended.
        try await waitUntil {
            let running = await sync.status.runningPasses
            return server.requestedPreviews.count == 2 && running == 0
        }
        #expect(await sync.holdsWork, "the screen's ring is owed")
        #expect(await sync.quiescence == nil)

        serves.set()
        let loop = Task { await sync.run() }
        sync.requestSync()
        _ = try await sync.untilQuiescent()
        #expect(try await fixture.store.windowReads.mediaAssets(for: [row])[row]?.thumbnailPath != nil)

        sync.finish()
        await loop.value
        for visibleLoop in visibleLoops {
            await visibleLoop.value
        }
        await fixture.store.shutdown()
    }
}

// MARK: - The rows on screen the server has no images of (ADR 0046 §7)

extension ImmichCatalogSyncTests {
    /// The account's side of the window's materializer: each original it is asked for is
    /// staged where its row lives and offered to enrichment, as `ImmichAccounts.downloadOriginal`
    /// does; one asked while it fails is a server that did not answer. Records every request
    /// in the order it reached the executor.
    private final class StagingOriginals: Sendable {
        let data: Data
        let store: CatalogStore
        private let failing = Mutex(false)
        private let absent: Set<String>
        private let asked = Mutex<[MaterializationCoordinator.Request]>([])

        /// `absent` names the assets, by folder, whose original the server answers it does not
        /// have.
        init(data: Data, store: CatalogStore, absent: Set<String> = []) {
            self.data = data
            self.store = store
            self.absent = absent
        }

        var requests: [MaterializationCoordinator.Request] {
            asked.withLock { $0 }
        }

        func fails(_ fails: Bool) {
            failing.withLock { $0 = fails }
        }

        func download(_ request: MaterializationCoordinator.Request) async -> MaterializationResult {
            asked.withLock { $0.append(request) }
            guard !failing.withLock({ $0 }) else {
                return MaterializationResult(outcome: .serverUnreachable, rerequestCount: 0, elapsedMs: 0)
            }
            guard !absent.contains(request.id.fileURL.deletingLastPathComponent().lastPathComponent) else {
                return MaterializationResult(outcome: .absentAtSource, rerequestCount: 0, elapsedMs: 0)
            }
            do {
                try FileManager.default.createDirectory(
                    at: request.id.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try data.write(to: request.id.fileURL)
            } catch {
                return MaterializationResult(outcome: .requestFailed, rerequestCount: 0, elapsedMs: 0)
            }
            await store.originalBecameLocal(request.id)
            return MaterializationResult(outcome: .materialized, rerequestCount: 0, elapsedMs: 0)
        }
    }

    // Validates: APP-065
    /// A row on screen the server has made no previews of is user work, as it is when it is
    /// opened: its original is downloaded at the loupe's priority and Otos renders its images
    /// from it, without the row being opened. A row off screen the server has none of downloads
    /// nothing, and a row the server has images of is painted from them, never its original.
    @Test func aRowOnScreenTheServerHasNoImagesOfIsRenderedFromItsOriginal() async throws {
        let fixture = try await FileFixture.make()
        let original = try Self.jpeg(width: 800, height: 600)
        let preview = try Self.jpeg(width: 300, height: 200)
        let size = Int64(original.count)
        let server = ScriptedServer(
            [[
                Self.asset("n", hasPreview: false), Self.asset("o", hasPreview: false), Self.asset("p"),
                Self.exif("n", size: size), Self.exif("o", size: size), Self.exif("p", size: size), Self.complete,
            ]],
            previews: { _ in preview }
        )
        let staging = StagingOriginals(data: original, store: fixture.store)
        let materializer = MaterializationCoordinator(
            store: fixture.store,
            executor: { request, _ in await staging.download(request) },
            volumeCapacity: ampleVolumeCapacity
        )
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity,
            originals: materializer
        )
        // The server serves the original's metadata in ranges, as it does every account row's
        // (ADR 0046 §5), so enrichment holds no row's claim when its original lands.
        let ranges = RemoteRangeReader(size: UInt64(original.count)) { offset, length, completion in
            let start = Int(offset)
            completion(.success(original.subdata(in: start ..< min(original.count, start + length))))
            return .settled
        }
        let enrichment = EnrichmentCoordinator(
            store: fixture.store,
            enricher: .live(thumbnailDirectory: fixture.directory),
            materializationRequester: materializer,
            remoteRangeAccess: RemoteRangeAccess(
                serves: { [rootPath = fixture.rootPath] in $0 == rootPath },
                resolve: { [rootPath = fixture.rootPath] id, _ in id.libraryRootPath == rootPath ? ranges : nil }
            )
        )
        await fixture.store.setSourceAnswering(true, for: fixture.rootPath)
        await materializer.start()
        await enrichment.start()
        #expect(await sync.pass() == .synced(listed: 3, deleted: 0, full: false))
        let loops = [Task { await sync.runVisible() }, Task { await sync.runOriginalsOnScreen() }]
        let onScreen = fixture.id("n/IMG.JPG")
        let offScreen = fixture.id("o/IMG.JPG")
        let painted = fixture.id("p/IMG.JPG")

        sync.showVisible([onScreen, painted])
        _ = try await sync.untilQuiescent()
        // Only the row on screen with nothing to draw, at the loupe's priority: off screen and
        // painted rows download nothing.
        try #require(staging.requests.map(\.id) == [onScreen])
        #expect(staging.requests.map(\.priority) == [.interactive])
        let rendered = try await waitForValue {
            let asset = try await fixture.store.windowReads.mediaAssets(for: [onScreen])[onScreen]
            return asset?.thumbnailPath != nil ? asset : nil
        }
        // Otos's own rendering, from the original: the server gave nothing to draw.
        #expect(rendered.renderedSourceSize == size)
        #expect(fixture.image(ThumbnailStore.relativeName(for: onScreen))?.width == 256)
        #expect(try await fixture.store.windowReads.mediaAssets(for: [offScreen])[offScreen]?.thumbnailPath == nil)

        sync.finish()
        for loop in loops {
            await loop.value
        }
        await enrichment.shutdown()
        await materializer.shutdown()
        await fixture.store.shutdown()
    }

    // Validates: APP-065
    /// The screen's originals keep the free-space floor the walk keeps (ADR 0027): at the floor
    /// none is asked for, and the hold answers the request, as a wait free space ends. A server
    /// that fails one download ends them, the rest unasked, and the request stays owed until a
    /// pass that syncs, after which they are downloaded.
    @Test func theScreensOriginalsKeepTheFloorAndStopWhenTheServerFails() async throws {
        let fixture = try await FileFixture.make()
        let original = try Self.jpeg(width: 80, height: 60)
        let size = Int64(original.count)
        let server = ScriptedServer([
            [Self.asset("a", hasPreview: false), Self.asset("b", hasPreview: false),
             Self.exif("a", size: size), Self.exif("b", size: size), Self.complete],
            [Self.complete],
        ])
        let staging = StagingOriginals(data: original, store: fixture.store)
        let materializer = MaterializationCoordinator(
            store: fixture.store,
            executor: { request, _ in await staging.download(request) },
            volumeCapacity: ampleVolumeCapacity
        )
        await materializer.start()
        let rows = [fixture.id("a/IMG.JPG"), fixture.id("b/IMG.JPG")]

        // At the floor: nothing is asked for, and nothing is owed.
        let atFloor = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store,
            volumeCapacity: { _ in FreeSpaceFloor.bytes }, originals: materializer
        )
        _ = await atFloor.pass()
        let heldLoops = [Task { await atFloor.runVisible() }, Task { await atFloor.runOriginalsOnScreen() }]
        atFloor.showVisible(rows)
        _ = try await atFloor.untilQuiescent()
        #expect(staging.requests.isEmpty)
        atFloor.finish()
        for loop in heldLoops {
            await loop.value
        }

        // A server that fails the first download: the second is not asked for.
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity,
            originals: materializer
        )
        staging.fails(true)
        let loops = [
            Task { await sync.run() }, Task { await sync.runVisible() }, Task { await sync.runOriginalsOnScreen() },
        ]
        sync.showVisible(rows)
        // Until the failed download's run ends, or the sync owes nothing, which a run that
        // answered the screen without asking for a download would.
        try await waitUntil {
            let running = await sync.status.runningPasses
            let owes = await sync.holdsWork
            return (!staging.requests.isEmpty && running == 0) || !owes
        }
        try #require(staging.requests.map(\.id) == [rows[0]])
        #expect(await sync.holdsWork, "the screen's downloads are owed")

        // The server answers again: the next pass that syncs gets them downloaded.
        staging.fails(false)
        sync.requestSync()
        _ = try await sync.untilQuiescent()
        #expect(staging.requests.map(\.id) == [rows[0], rows[0], rows[1]])
        #expect(rows.allSatisfy { FileManager.default.fileExists(atPath: $0.fileURL.path(percentEncoded: false)) })

        sync.finish()
        for loop in loops {
            await loop.value
        }
        await materializer.shutdown()
        await fixture.store.shutdown()
    }
}

// MARK: - A listing never waits for the walk (#20)

extension ImmichCatalogSyncTests {
    // Validates: APP-063, APP-065
    /// A ring while the walk over the rows owed the server's images is under way lists the
    /// stream's new lines then, not when the walk ends: the walk's first preview is held until
    /// the ring's line is in the catalog. The walk carries on from where it was, never
    /// restarted, and the row listed during it gets its images too.
    @Test func aRingDuringTheImageWalkListsAtOnceAndTheWalkCarriesOn() async throws {
        let fixture = try await FileFixture.make()
        let preview = try Self.jpeg(width: 300, height: 200)
        let store = fixture.store
        let listedDuringWalk = fixture.id("b/IMG.JPG")
        let server = ScriptedServer(
            [
                [Self.asset("a1"), Self.asset("a2"), Self.exif("a1", size: 1), Self.exif("a2", size: 1), Self.complete],
                [Self.asset("b"), Self.exif("b", size: 1), Self.complete],
            ],
            previews: { _ in preview },
            previewHold: { assetID in
                guard assetID == "a1" else {
                    return
                }
                // The walk cannot pass its first row until a listing has run beside it.
                try await waitUntil {
                    try await store.windowReads.mediaAssets(for: [listedDuringWalk])[listedDuringWalk] != nil
                }
            }
        )
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: store, volumeCapacity: ampleVolumeCapacity
        )
        let loop = Task { await sync.run() }

        sync.requestSync()
        // The walk is under way, held at its first row.
        try await waitUntil { server.requestedPreviews == ["a1"] }
        // The account's poll rings during the walk.
        sync.requestSync()

        let rows = [fixture.id("a1/IMG.JPG"), fixture.id("a2/IMG.JPG"), listedDuringWalk]
        try await waitUntil {
            let assets = try await store.windowReads.mediaAssets(for: rows)
            return rows.allSatisfy { assets[$0]?.thumbnailPath != nil }
        }
        #expect(server.requestedPreviews == ["a1", "a2", "b"], "the walk carried on from its held row")
        #expect(server.streamsFromZero.count == 2)

        sync.finish()
        await loop.value
        await store.shutdown()
    }

    // Validates: APP-065
    /// A server's answer that it has no original for one asset (a 404) is an answer about that
    /// asset, as it is for a preview: the row is skipped and not asked for again while its file
    /// is the same, and the rows after it on screen are still downloaded.
    @Test func anOriginalTheServerDoesNotHaveHoldsBackNoOtherRowOnScreen() async throws {
        let fixture = try await FileFixture.make()
        let original = try Self.jpeg(width: 80, height: 60)
        let size = Int64(original.count)
        let server = ScriptedServer([[
            Self.asset("gone", hasPreview: false), Self.asset("b", hasPreview: false),
            Self.exif("gone", size: size), Self.exif("b", size: size), Self.complete,
        ]])
        let staging = StagingOriginals(data: original, store: fixture.store, absent: ["gone"])
        let materializer = MaterializationCoordinator(
            store: fixture.store,
            executor: { request, _ in await staging.download(request) },
            volumeCapacity: ampleVolumeCapacity
        )
        await materializer.start()
        let sync = ImmichCatalogSync(
            rootPath: fixture.rootPath, source: server, store: fixture.store, volumeCapacity: ampleVolumeCapacity,
            originals: materializer
        )
        _ = await sync.pass()
        let rows = [fixture.id("gone/IMG.JPG"), fixture.id("b/IMG.JPG")]

        #expect(await sync.downloadOriginalsOnScreen(rows) == .finished(downloaded: 1))
        #expect(staging.requests.map(\.id) == rows)
        #expect(await sync.downloadOriginalsOnScreen(rows) == .finished(downloaded: 0))
        #expect(staging.requests.map(\.id) == rows, "neither is asked for again")

        await materializer.shutdown()
        await fixture.store.shutdown()
    }
}
