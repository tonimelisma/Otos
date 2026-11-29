import Foundation
@testable import OtosKit
import Synchronization
import Testing

@Suite(.testScope)
struct EnrichmentCoordinatorTests {
    // Validates: ENR-009
    @Test func unchangedAdmissionRejectionsEmitOneTransitionAcrossOneHundredWakes() async {
        let coordinator = EnrichmentCoordinator(
            store: makeTestStore(location: .inMemory),
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient }
        )
        for _ in 0 ..< 100 {
            await coordinator.recordEnrichmentAdmission(
                rejections: [.videoEnrichCap: 25],
                admitted: 0
            )
        }
        #expect(await coordinator.enrichmentAdmissionTransitionCount == 1)
        await coordinator.recordEnrichmentAdmission(rejections: [:], admitted: 1)
        #expect(await coordinator.enrichmentAdmissionTransitionCount == 2)
    }

    @Test func enrichmentCoordinatorCapsVideosAndSkipsRejectedQueueHead() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let store = makeTestStore(
            location: .inMemory,
            scanner: fixedScanner([
                ("v1.mov", 100, "public.mpeg-4"),
                ("v2.mov", 100, "public.mpeg-4"),
                ("v3.mov", 100, "public.mpeg-4"),
                ("still.jpg", 100, "public.jpeg"),
            ])
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 4 }

        var policy = EnrichmentAdmissionPolicy.production
        policy.videoEnrichCap = 2
        policy.enrichConcurrency = 8
        let blocker = CountingBlockingEnrichment()
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: blocker.enricher(),
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized },
            enrichConcurrency: 8,
            claimBatchSize: 8,
            admissionPolicy: policy
        )
        await coordinator.start()
        await blocker.waitForStartedCount(3)

        #expect(await coordinator.inFlightEnrichVideoCount == 2)
        let started = await blocker.startedRelativePaths()
        #expect(started.filter { $0.hasSuffix(".mov") }.count == 2)
        #expect(started.contains("still.jpg"))

        await blocker.release()
        await coordinator.shutdown()
    }

    // Validates: ENR-011
    @Test func eagerDeviceStagingDownloadsStillItemsBeforeVideos() async throws {
        let temp = try makeTestDirectory()
        let rootPath = LibraryRootPath(
            rawValue: temp.appending(path: "DeviceStaging/Camera").path(percentEncoded: false)
        )
        let store = makeTestStore(location: .inMemory)
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized }
        )
        let seeds = [
            deviceStagingSeed(rootPath: rootPath, relativePath: "video.mov", captureSeconds: 50, isVideo: true),
            deviceStagingSeed(rootPath: rootPath, relativePath: "still-b.jpg", captureSeconds: 200, isVideo: false),
            deviceStagingSeed(rootPath: rootPath, relativePath: "still-a.jpg", captureSeconds: 100, isVideo: false),
        ]

        await coordinator.stageDevice(seeds)
        let work = await coordinator.dequeueMaterializationSubmissions()

        #expect(work.map(\.id.relativePath.rawValue) == ["still-b.jpg", "still-a.jpg", "video.mov"])
    }

    @Test func shutdownReleasesQueuedAndInFlightClaims() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let relativeNames = ["a.jpg", "b.jpg", "c.jpg"]

        let store = makeTestStore(
            location: .inMemory,
            scanner: fixedScanner(relativeNames)
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 3 }

        let blocker = BlockingEnrichment()
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: blocker.enricher(),
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized },
            enrichConcurrency: 1,
            claimBatchSize: 3
        )
        await coordinator.start()
        await blocker.waitForStarted()

        await blocker.release()
        await coordinator.shutdown()
        let reclaimed = try await store.enrichmentCandidates(limit: 3, room: .unlimited, videoFaces: .admitted)

        #expect(Set(reclaimed.map(\.asset.relativePath.rawValue)) == Set(relativeNames))
        try await store.releaseEnrichmentClaims(reclaimed.map(\.asset.id))
    }

    // Validates: ENR-009
    /// The eject drain drops work that was claimed but not started, and returns when the
    /// work that was running finishes — not after an interval.
    @Test func drainDropsQueuedWorkAndReturnsWhenRunningWorkFinishes() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Card", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let relativeNames = ["a.jpg", "b.jpg", "c.jpg"]
        let store = makeTestStore(location: .inMemory, scanner: fixedScanner(relativeNames))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 3 }
        let rootPath = try CatalogPath.normalizedDirectoryPath(for: root)

        let enrichment = CountingBlockingEnrichment()
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: enrichment.enricher(),
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized },
            enrichConcurrency: 1,
            claimBatchSize: 3
        )
        await coordinator.start()
        await enrichment.waitForStartedCount(1)
        let running = try #require(await enrichment.startedRelativePaths().first)

        let returned = Mutex(false)
        let drain = Task {
            await coordinator.drainWork(under: rootPath)
            returned.withLock { $0 = true }
        }
        try await waitUntil { await coordinator.drainWaiterCount == 1 }
        #expect(!returned.withLock { $0 }, "the drain returned while enrichment was still running")

        await enrichment.release()
        await drain.value
        #expect(
            await Set(enrichment.startedRelativePaths()) == [running],
            "work the drain dropped started anyway"
        )
        await coordinator.shutdown()
    }

    // Validates: ENR-018
    /// ENR-018: a row the user is looking at is claimed ahead of queued background work and
    /// outside the claim window. With the window full of slow background claims, the next
    /// free slot goes to the visible row, not to the next queued one.
    @Test func aVisibleRowStartsBeforeQueuedBackgroundWork() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let names = ["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg", "f.jpg"]
        let store = makeTestStore(location: .inMemory, scanner: fixedScanner(names))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        let scanned = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 6 }
        let visibleID = try #require(scanned.testAssets.first { $0.relativePath.rawValue == "f.jpg" }?.id)

        let gate = PathGateEnrichment()
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: gate.enricher(),
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized },
            enrichConcurrency: 1,
            claimBatchSize: 3,
            claimWindowLimit: 3
        )
        await coordinator.start()
        await gate.waitForStartedCount(1)
        // Equal capture dates claim in path order: "a.jpg" runs, "b.jpg" and "c.jpg" fill
        // the rest of the window.
        #expect(await gate.startedRelativePaths() == ["a.jpg"])
        #expect(await coordinator.readyClaims.count == 3)

        await coordinator.updateViewport([visibleID])
        await gate.release("a.jpg")
        await gate.waitForStartedCount(2)

        #expect(await gate.startedRelativePaths() == ["a.jpg", "f.jpg"])
        await gate.releaseAll()
        await coordinator.shutdown()
    }

    // Validates: ENR-017
    /// ENR-017: once an import starts copying from a card, the work queued on the card is
    /// dropped and nothing new starts there; the work already reading finishes. When the
    /// import ends the card enriches again.
    @Test func queuedCardWorkIsDroppedWhileTheCardIsImported() async throws {
        let temp = try makeTestDirectory()
        let card = temp.appending(path: "CARD", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        let store = makeTestStore(location: .inMemory, scanner: fixedScanner(["a.jpg", "b.jpg", "c.jpg"]))
        try await store.start(scansSavedLibraries: false)
        try await store.attachRemovableVolume(
            mountURL: card,
            identity: .volume(uuid: "test-card"),
            displayName: "CARD",
            isEjectable: true,
            capabilities: .unknown
        )
        let cardPath = try CatalogPath.normalizedDirectoryPath(for: card)
        _ = try await waitForCatalogStoreState(store) { state in
            state.removableSources.contains { $0.path == cardPath && !$0.isScanning }
        }

        let gate = PathGateEnrichment()
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: gate.enricher(),
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized },
            enrichConcurrency: 1,
            claimBatchSize: 3,
            claimWindowLimit: 3
        )
        await coordinator.start()
        await gate.waitForStartedCount(1)
        #expect(await coordinator.readyClaims.count == 3)

        let batch = ImportBatchID()
        await store.beginImportSourceRead(batch, source: cardPath)
        try await waitUntil { await coordinator.readyClaims.count == 1 }
        await gate.release("a.jpg")
        try await waitUntil { await coordinator.readyClaims.isEmpty }
        #expect(await gate.startedRelativePaths() == ["a.jpg"])

        // The card is offered again, so a second card row starts; which one is the retry
        // ledger's to decide and not this test's.
        await store.endImportSourceRead(batch, source: cardPath)
        await gate.waitForStartedCount(2)
        await gate.releaseAll()
        await coordinator.shutdown()
    }

    // Validates: ENR-001
    @Test func visibleThumbnailLifecycleEnrichesViewportPriorityAssets() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let store = makeTestStore(
            location: .inMemory,
            scanner: fixedScanner(["a.jpg", "b.jpg"])
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        let scanned = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 2 }
        let visibleID = try #require(scanned.testAssets.first { $0.relativePath.rawValue == "a.jpg" }?.id)

        let coordinator = visibleLifecycleCoordinator(store: store)
        await coordinator.updateViewport([visibleID])
        await coordinator.start()

        let enriched = try await waitForCatalogStoreState(store) { snapshot in
            snapshot.testAssets.count == 2 && snapshot.testAssets.allSatisfy { !$0.needsEnrichment(.products) }
        }
        await coordinator.shutdown()

        let visible = try #require(enriched.testAssets.first { $0.relativePath.rawValue == "a.jpg" })
        #expect(visible.thumbnailPath?.hasPrefix("thumb-") == true)
        #expect(enriched.testAssets.allSatisfy { !$0.needsEnrichment(.products) })
    }

    // Validates: ENR-014
    @Test func enrichesMaterializedAndDownloadsThenEnrichesDataless() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let rootPath = try CatalogPath.normalizedDirectoryPath(for: root)
        let relativeNames = ["a.jpg", "b.jpg", "c.jpg"]

        let store = makeTestStore(
            location: .inMemory,
            scanner: fixedScanner(relativeNames)
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 3 }

        // "b.jpg" begins dataless; the others materialized. The enricher discovers dataless
        // via the fake status; the materializer flips it to materialized.
        let datalessPath = rootPath.url.appending(path: "b.jpg", directoryHint: .notDirectory)
            .path(percentEncoded: false)
        let state = FakeMaterialization(dataless: [datalessPath])
        let captureDate = Date(timeIntervalSince1970: 700)
        let enricher = MediaEnricher { id, access, size, mtime, _, _ in
            let url = access.localURL ?? id.fileURL
            if await state.isDataless(url.path(percentEncoded: false)) {
                return .notMaterialized
            }
            return .complete(
                EnrichmentResult(
                    id: id,
                    metadata: AssetMetadata(timestamps: [.absolute(instant: captureDate)], cameraModel: "Cam"),
                    thumbnailPath: "t.jpg",
                    sourceSize: size,
                    sourceMTimeSeconds: mtime,
                    contentHash: .empty
                )
            )
        }
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: enricher,
            materialize: { url in
                await state.materialize(url.path(percentEncoded: false))
                return .testMaterialized
            },
            originalStatus: { _ in .materialized }
        )
        await coordinator.start()

        let enriched = try await waitForCatalogStoreState(store) { snapshot in
            snapshot.testAssets.count == 3 && snapshot.testAssets.allSatisfy { !$0.needsEnrichment(.products) }
        }
        await coordinator.shutdown()

        #expect(enriched.testAssets.allSatisfy { $0.thumbnailPath == "t.jpg" })
        #expect(enriched.testAssets.allSatisfy { $0.captureLocalTime == CaptureLocalTime(readingOf: captureDate) })
    }

    @Test func transientOutcomeIsRetriedUntilComplete() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let store = makeTestStore(location: .inMemory, scanner: fixedScanner(["a.jpg"]))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 1 }

        // Fail transiently the first two attempts, then succeed.
        let attempts = AttemptCounter()
        let enricher = MediaEnricher { id, _, size, mtime, _, _ in
            if await attempts.next() < 2 {
                return .transient
            }
            return .complete(
                EnrichmentResult(
                    id: id,
                    metadata: AssetMetadata(),
                    thumbnailPath: "t.jpg",
                    sourceSize: size,
                    sourceMTimeSeconds: mtime,
                    contentHash: .empty
                )
            )
        }
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: enricher,
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized }
        )
        await coordinator.start()

        let enriched = try await waitForCatalogStoreState(store) { snapshot in
            snapshot.testAssets.first?.needsEnrichment(.products) == false
        }
        await coordinator.shutdown()
        #expect(enriched.testAssets.first?.thumbnailPath == "t.jpg")
        #expect(await attempts.total >= 3)
    }

    @Test func droppedStaleResultReWakesAndReEnriches() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let store = makeTestStore(location: .inMemory, scanner: fixedScanner(["a.jpg"]))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 1 }

        // The first completion reports a stale source size (the scanner's asset is 100
        // bytes), so the store drops it. Without a re-wake the asset would stay
        // needsEnrichment forever; with it, the coordinator retries with a matching result.
        let attempts = AttemptCounter()
        let enricher = MediaEnricher { id, _, size, mtime, _, _ in
            let attempt = await attempts.next()
            let reportedSize: Int64 = attempt == 0 ? (size ?? 0) + 1000 : (size ?? -1)
            return .complete(
                EnrichmentResult(
                    id: id,
                    metadata: AssetMetadata(),
                    thumbnailPath: "t.jpg",
                    sourceSize: reportedSize,
                    sourceMTimeSeconds: mtime,
                    contentHash: .empty
                )
            )
        }
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: enricher,
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized }
        )
        await coordinator.start()

        let enriched = try await waitForCatalogStoreState(store) { snapshot in
            snapshot.testAssets.first?.needsEnrichment(.products) == false
        }
        await coordinator.shutdown()
        #expect(enriched.testAssets.first?.thumbnailPath == "t.jpg")
        #expect(await attempts.total >= 2)
    }

    @Test func zeroByteClaimedAssetShortCircuitsWithoutMaterializeOrEnricher() async throws {
        let root = try makeTestDirectory().appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = makeTestStore(
            location: .inMemory,
            scanner: fixedScanner([("empty.jpg", 0), ("ok.jpg", 100)])
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 2 }

        let enrichCalls = AttemptCounter()
        let materializeCalls = AttemptCounter()
        let enricher = MediaEnricher { id, _, size, mtime, _, _ in
            _ = await enrichCalls.next()
            #expect(id.relativePath.rawValue == "ok.jpg")
            return .complete(EnrichmentResult(
                id: id, metadata: AssetMetadata(), thumbnailPath: "t.jpg",
                sourceSize: size, sourceMTimeSeconds: mtime, contentHash: .empty
            ))
        }
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: enricher,
            materialize: { _ in
                _ = await materializeCalls.next()
                Issue.record("materialize must not run for zero-byte short-circuit")
                return .testMaterialized
            },
            originalStatus: { _ in .materialized }
        )
        await coordinator.start()
        let enriched = try await waitForCatalogStoreState(store) {
            $0.testAssets.count == 2 && $0.testAssets.allSatisfy { !$0.needsEnrichment(.products) }
        }
        await coordinator.shutdown()

        let empty = try #require(enriched.testAssets.first { $0.relativePath.rawValue == "empty.jpg" })
        let ok = try #require(enriched.testAssets.first { $0.relativePath.rawValue == "ok.jpg" })
        #expect(empty.byteSize == 0)
        #expect(empty.thumbnailPath == nil)
        #expect(empty.metadataSourceSize == 0)
        #expect(empty.metadataSourceMTimeSeconds == 1000)
        #expect(!empty.needsEnrichment(.products))
        #expect(ok.thumbnailPath == "t.jpg")
        #expect(!ok.needsEnrichment(.products))
        #expect(await enrichCalls.total == 1)
        #expect(await materializeCalls.total == 0)
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["OTOS_SCALE_TEST"] == "1")
    )
    func largeDatalessLibraryKeepsClaimAndMaterializationHandoffBounded() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let names = (0 ..< 25000).map { "asset-\($0).jpg" }
        let store = makeTestStore(location: .inMemory, scanner: fixedScanner(names))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) {
            !$0.isScanning && $0.testAssets.count == names.count
        }

        let executor = HeldMaterializationExecutor()
        let materializer = MaterializationCoordinator(
            store: store,
            executor: { request, _ in await executor.run(request.id.fileURL) },
            volumeCapacity: ampleVolumeCapacity,
            status: { _ in .dataless }
        )
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: MediaEnricher { _, _, _, _, _, _ in .notMaterialized },
            materializationRequester: materializer,
            claimBatchSize: 32
        )
        await materializer.start()
        await coordinator.start()
        try await executor.waitForStarts(1)

        let handoff = EnrichmentMaterializationHandoffPolicy.production()
        let perRoot = MaterializationAdmissionPolicy.production.backgroundPerRootCap
        try await waitUntil(every: .milliseconds(10)) {
            await coordinator.workStateSnapshot().materializing >= handoff.backgroundOutstandingPerRoot
        }

        let state = await coordinator.workStateSnapshot()
        #expect(state.claimed <= 32)
        #expect(state.materializing == handoff.backgroundOutstandingPerRoot)
        #expect(await materializer.stateSnapshot().inFlight == perRoot)

        await coordinator.shutdown()
        #expect(await materializer.stateSnapshot().waiters == 0)
        await materializer.shutdown()
    }

    // MARK: - An idle coordinator writes nothing

    // Validates: ENR-008
    /// ENR-009: a background claim that found nothing is not asked again until a Store change
    /// or a claim the coordinator gave back moves its inputs: an empty claim is still a write
    /// transaction, and an idle coordinator writes nothing.
    @Test func anEmptyClaimIsNotAskedAgainUntilItsInputsMove() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = makeTestStore(location: .databaseFile(temp.appending(path: "db/catalog.sqlite")))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning }
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized },
            claimBatchSize: 8,
            schedule: EnrichmentSchedule(retrySchedule: .production),
            claimWindowLimit: 32
        )
        func claims() -> Int {
            store.use().connections.holds.filter { $0.operation == "claimedEnrichmentCandidates" }.reduce(0) { $0 + $1.count }
        }
        let start = claims()
        _ = await coordinator.dequeueEnrichmentWork()
        #expect(claims() == start + 1, "the first pass asks")
        _ = await coordinator.dequeueEnrichmentWork()
        _ = await coordinator.dequeueEnrichmentWork()
        #expect(claims() == start + 1, "nothing moved, so nothing is asked")
        await coordinator.markDirtyAndSignal()
        _ = await coordinator.dequeueEnrichmentWork()
        #expect(claims() == start + 2, "a Store change moves the claim's inputs")
        await coordinator.shutdown()
    }

    // MARK: - Claim-window release and retry exhaustion

    // Validates: ENR-009
    @Test func exhaustedBackgroundRetriesReleaseClaimWindowForFreshCandidate() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = makeTestStore(location: .inMemory, scanner: fixedScanner(["fresh.jpg"]))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        let scanned = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 1 }
        let freshID = try #require(scanned.testAssets.first?.id)

        // The coordinator starts with 32 permanently-failing background demands already
        // at the in-window retry bound. They hold no real Store row, isolating the
        // window-capacity behavior from Store bookkeeping.
        let badRoot = LibraryRootPath(rawValue: temp.appending(path: "Bad").path(percentEncoded: false))
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        var badIDs: [MediaAssetID] = []
        for index in 0 ..< 32 {
            let badID = MediaAssetID(
                libraryRootPath: badRoot,
                relativePath: MediaRelativePath(rawValue: "bad-\(index).jpg")
            )
            schedule.demand(
                EnrichmentCoordinator.DownloadWork(
                    id: badID, url: badID.fileURL, sourceSize: 100, captureLocalTime: nil,
                    isVideo: false, isDeviceStaging: false, attemptCount: 4, retryNotBefore: nil
                ),
                ownsStoreClaim: true,
                outstandingLimit: 32
            )
            badIDs.append(badID)
        }
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized },
            claimBatchSize: 8,
            schedule: schedule,
            claimWindowLimit: 32
        )
        #expect(await coordinator.workStateSnapshot().materializationPending == 32)

        // Materialization demands do not consume ready-enrichment capacity, so a
        // fresh materialized candidate can still enter the enrichment pool.
        let admittedWork = await coordinator.dequeueEnrichmentWork()
        #expect(admittedWork.map(\.id) == [freshID])

        // Each of the 32 exceeds its retry bound on this failure, which releases its
        // claim-window slot and hands pacing to the ledger instead of holding the slot
        // (the ledger side is `EnrichmentScheduleTests`).
        for badID in badIDs {
            let work = EnrichmentCoordinator.DownloadWork(
                id: badID, url: badID.fileURL, sourceSize: 100, captureLocalTime: nil,
                isVideo: false, isDeviceStaging: false, attemptCount: 4, retryNotBefore: nil
            )
            await coordinator.finishDownload(
                work,
                result: MaterializationResult(outcome: .requestFailed, rerequestCount: 0, elapsedMs: 1),
                attemptMs: 1
            )
        }

        #expect(await coordinator.workStateSnapshot().materializationPending == 0)

        // The ready candidate remains in the independent ready pool; the exhausted
        // materialization demands no longer occupy a ready-enrichment slot.
        #expect(await coordinator.workStateSnapshot().readyQueued == 0)
        #expect(await coordinator.workStateSnapshot().enriching == 1)
    }

    // Validates: ENR-009
    /// ENR-009: a claimed row the ledger paces is deferred back to the Store while its
    /// source signature matches, and claimed at once when the source changed since the
    /// ledger entry was written.
    @Test func retryLedgerDefersMatchingSignatureAndResetsOnChange() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = makeTestStore(location: .inMemory, scanner: fixedScanner([("a.jpg", 100)]))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        let scanned = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 1 }
        let id = try #require(scanned.testAssets.first?.id)

        let paced = pacedSchedule([(id, 100)])
        let deferring = EnrichmentCoordinator(
            store: store,
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized },
            schedule: paced
        )
        let deferred = await deferring.dequeueEnrichmentWork()
        #expect(deferred.isEmpty)
        #expect(await deferring.workStateSnapshot().claimed == 0)
        await deferring.shutdown()

        // The ledger saw a 999-byte source; the row is 100 bytes now.
        let changed = EnrichmentCoordinator(
            store: store,
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized },
            schedule: pacedSchedule([(id, 999)])
        )
        let claimed = await changed.dequeueEnrichmentWork()
        #expect(claimed.map(\.id) == [id])
        await changed.shutdown()
    }

    @Test func retryLedgerSkipsPastBlockedCandidatesWithinBoundedPasses() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // "blocked-*" sorts before "fresh" so Store's deterministic ordering
        // (same capture date, tie-broken by relative path) ranks every blocked
        // candidate ahead of the one real candidate.
        let names = (0 ..< 4).map { "blocked-\($0).jpg" } + ["fresh.jpg"]
        let store = makeTestStore(location: .inMemory, scanner: fixedScanner(names))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        let scanned = try await waitForCatalogStoreState(store) {
            !$0.isScanning && $0.testAssets.count == names.count
        }
        let freshID = try #require(scanned.testAssets.first { $0.relativePath.rawValue == "fresh.jpg" }?.id)

        // A small claim batch (2) against 4 ledger-paced candidates forces multiple
        // claim/defer passes before "fresh" is ever reached.
        let blocked = scanned.testAssets.filter { $0.relativePath.rawValue != "fresh.jpg" }
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized },
            enrichConcurrency: 2,
            claimBatchSize: 2,
            schedule: pacedSchedule(blocked.map { ($0.id, $0.byteSize) })
        )

        let claimed = await coordinator.dequeueEnrichmentWork()
        #expect(claimed.map(\.id) == [freshID])
    }

    // Validates: ENR-011
    /// A camera attach offers every catalog item at once, while only
    /// `globalOutstandingLimit` may be outstanding. `stageDevice` must queue the
    /// overflow rather than take `seeds.prefix(available)` and discard the rest,
    /// because nothing would recover them: the catalog flow runs once per attach, and
    /// an unstaged device file fails `lstat`, so readiness routing answers `.unknown`
    /// and retries readiness rather than creating a demand. A camera with more items
    /// than the limit would never fully stage, and so never fully enrich — while
    /// ENR-011 says every connected-source item is staged.
    @Test func stageDeviceQueuesEverySeedPastTheOutstandingLimit() async {
        let coordinator = EnrichmentCoordinator(
            store: makeTestStore(location: .inMemory),
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized }
        )
        let rootPath = LibraryRootPath(rawValue: "/DeviceStaging/BigCamera")
        let limit = EnrichmentMaterializationHandoffPolicy.production().globalOutstandingLimit
        let total = limit * 3
        let seeds = (0 ..< total).map { index in
            deviceStagingSeed(
                rootPath: rootPath,
                relativePath: "IMG_\(index).jpg",
                captureSeconds: TimeInterval(index),
                isVideo: false
            )
        }

        await coordinator.stageDevice(seeds)

        let snapshot = await coordinator.workStateSnapshot()
        // Nothing is discarded: everything offered is either an outstanding demand or
        // still queued for one.
        let accounted = snapshot.materializationPending + snapshot.materializationInFlight + snapshot.deviceSeedsQueued
        #expect(accounted == total)
        #expect(snapshot.deviceSeedsQueued > 0, "a camera larger than the limit must leave seeds queued, not dropped")
        await coordinator.shutdown()
    }

    /// D1's whole point, as observable behaviour. A camera that answers ranged reads is
    /// not seeded for download at all: its rows enrich from a few kilobytes each, so
    /// transferring them first would be moving the entire card to read a date that sits a
    /// few kilobytes into each file. On the measured session that was 36.5 GB and ~45
    /// minutes before the Import button could appear.
    @Test func aRangeCapableDeviceIsNotSeededForDownload() async {
        let coordinator = EnrichmentCoordinator(
            store: makeTestStore(location: .inMemory),
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized }
        )
        let rootPath = LibraryRootPath(rawValue: "/DeviceStaging/RangedCamera")
        await coordinator.markRangeCapable(rootPath)

        await coordinator.stageDevice((0 ..< 40).map { index in
            deviceStagingSeed(
                rootPath: rootPath,
                relativePath: "IMG_\(index).arw",
                captureSeconds: TimeInterval(index),
                isVideo: false
            )
        })

        let snapshot = await coordinator.workStateSnapshot()
        #expect(snapshot.materializationPending == 0)
        #expect(snapshot.materializationInFlight == 0)
        #expect(
            snapshot.deviceSeedsQueued == 0,
            "a device that can be read by range must transfer nothing to be planned"
        )
        await coordinator.shutdown()
    }

    /// The fallback that keeps D1 safe. A device that fails its capability probe is never
    /// marked, and stages exactly as every device did before this path existed —
    /// `GetPartialObject` is optional in MTP, so this is the normal case for some hardware
    /// rather than an error path.
    @Test func aDeviceThatCannotServeRangesStillStagesEverything() async {
        let coordinator = EnrichmentCoordinator(
            store: makeTestStore(location: .inMemory),
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized }
        )
        let rootPath = LibraryRootPath(rawValue: "/DeviceStaging/OldCamera")
        let total = 40

        await coordinator.stageDevice((0 ..< total).map { index in
            deviceStagingSeed(
                rootPath: rootPath,
                relativePath: "IMG_\(index).jpg",
                captureSeconds: TimeInterval(index),
                isVideo: false
            )
        })

        let snapshot = await coordinator.workStateSnapshot()
        #expect(
            snapshot.materializationPending + snapshot.materializationInFlight
                + snapshot.deviceSeedsQueued == total,
            "without a proven ranged read, every item must still be staged"
        )
        await coordinator.shutdown()
    }

    /// Without a resolvable session, a row falls back to its local file — so a camera that
    /// detaches between seeding and enriching degrades to the staging path rather than
    /// reading from a session that is gone.
    @Test func aRowWithoutALiveSessionFallsBackToItsLocalFile() async {
        let coordinator = EnrichmentCoordinator(
            store: makeTestStore(location: .inMemory),
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized }
        )
        let rootPath = LibraryRootPath(rawValue: "/DeviceStaging/GoneCamera")
        await coordinator.markRangeCapable(rootPath)
        let id = MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: "a.arw"))
        let work = EnrichmentCoordinator.EnrichWork(
            id: id,
            url: id.fileURL,
            sourceSize: 1024,
            sourceMTimeSeconds: nil,
            isVideo: false,
            captureLocalTime: nil,
            isDeviceStaging: true,
            scope: .metadata,
            purpose: .info
        )

        let access = await coordinator.byteAccess(for: work)

        #expect(access.localURL == id.fileURL, "no live session means no ranged read")
        await coordinator.shutdown()
    }

    /// The defect a live 991-item card found, which no unit test had caught.
    ///
    /// A range-capable device's rows are routed to enrichment by their ranged reads, before
    /// locality is asked: a camera row has no file in its staging folder, and reading it in
    /// ranges needs none, so it is dispatched, never parked on a readiness retry or demanded
    /// as a whole-file download.
    @Test func rowsOnARangeCapableDeviceAreDispatchedDespiteHavingNoLocalFile() async throws {
        let store = makeTestStore(location: .inMemory, scanCadence: .milliseconds(10))
        try await store.start(scansSavedLibraries: false)
        let rootPath = try await store.attachDeviceMTP(
            stagingRootURL: URL(fileURLWithPath: "/tmp/RangedCameraRoute", isDirectory: true),
            identity: .camera(id: "ranged-route"),
            displayName: "Camera"
        )
        let scan = try await store.beginSourceListing(rootPath: rootPath)
        try await store.recordSourceListingBatch([
            ScannedMediaFile(
                relativePath: MediaRelativePath(rawValue: "DSC00001.ARW"),
                name: "DSC00001.ARW",
                contentTypeIdentifier: "com.sony.arw-raw-image",
                byteSize: 42_680_320,
                createdAt: nil,
                contentModifiedAt: nil
            ),
        ], scan: scan)

        let coordinator = EnrichmentCoordinator(
            store: store,
            // `.unknown` is what the filesystem really answers for a camera row: no file
            // exists at the staging path, so `lstat` fails.
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .unknown }
        )
        await coordinator.markRangeCapable(rootPath)

        let work = await coordinator.dequeueEnrichmentWork()

        #expect(
            work.contains { $0.id.libraryRootPath == rootPath },
            "a row whose bytes are reachable by range must be dispatched, not parked on a retry that cannot resolve"
        )
        await coordinator.shutdown()
    }

    // Validates: ENR-014
    /// Readiness asks the one owner of where an original is (`locality(of:)`, ADR 0046 §4),
    /// never the file's `SF_DATALESS` flag, which says nothing for a source that stages its
    /// originals: a camera row whose original is not in its staging folder is not ready for
    /// byte work, and is demanded from the device rather than parked on a probe that can
    /// never succeed.
    @Test func aStagedOriginalNotYetCopiedIsDemandedNotEnriched() async throws {
        let store = makeTestStore(location: .inMemory, scanCadence: .milliseconds(10))
        try await store.start(scansSavedLibraries: false)
        let rootPath = try await store.attachDeviceMTP(
            stagingRootURL: makeTestDirectory().appending(path: "Camera", directoryHint: .isDirectory),
            identity: .camera(id: "staged-route"),
            displayName: "Camera"
        )
        let scan = try await store.beginSourceListing(rootPath: rootPath)
        try await store.recordSourceListingBatch([
            ScannedMediaFile(
                relativePath: MediaRelativePath(rawValue: "DSC00002.JPG"),
                name: "DSC00002.JPG",
                contentTypeIdentifier: "public.jpeg",
                byteSize: 4096,
                createdAt: nil,
                contentModifiedAt: nil
            ),
        ], scan: scan)
        await store.endSourceListing(scan: scan)
        let id = MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: "DSC00002.JPG"))

        let executor = HeldMaterializationExecutor()
        let materializer = MaterializationCoordinator(
            store: store,
            executor: { request, _ in await executor.run(request.id.fileURL) },
            volumeCapacity: ampleVolumeCapacity
        )
        #expect(await materializer.locality(of: id) == .fetchable)
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materializationRequester: materializer
        )

        let work = await coordinator.dequeueEnrichmentWork()

        #expect(!work.contains { $0.id == id }, "an original not yet copied from the camera has no bytes to read")
        let state = await coordinator.workStateSnapshot()
        #expect(state.materializationPending + state.materializationInFlight == 1)
        await coordinator.shutdown()
        await materializer.shutdown()
    }

    /// The other half: a device that is *not* range-capable must still be governed by the
    /// filesystem, so a row with no local bytes routes to materialization rather than being
    /// handed to an enricher that has nothing to read.
    @Test func rowsOnADeviceWithoutRangedReadsStillFollowTheFilesystem() async {
        let coordinator = EnrichmentCoordinator(
            store: makeTestStore(location: .inMemory),
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .unknown }
        )
        let rootPath = LibraryRootPath(rawValue: "/DeviceStaging/PlainCamera")
        let id = MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: "a.arw"))
        let work = EnrichmentCoordinator.EnrichWork(
            id: id, url: id.fileURL, sourceSize: 1024, sourceMTimeSeconds: nil,
            isVideo: false, captureLocalTime: nil, isDeviceStaging: true, scope: .metadata,
            purpose: .info
        )

        #expect(await coordinator.byteAccess(for: work).localURL == id.fileURL)
        await coordinator.shutdown()
    }

    @Test func stageDeviceSkipsSeedAlreadyMaterializing() async {
        let coordinator = EnrichmentCoordinator(
            store: makeTestStore(location: .inMemory),
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materialize: { _ in .testMaterialized },
            originalStatus: { _ in .materialized }
        )
        let rootPath = LibraryRootPath(rawValue: "/DeviceStaging/Camera")
        let id = MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: "video.mov"))
        await coordinator.stageDevice([
            EnrichmentCoordinator.DeviceStagingSeed(
                id: id, sourceSize: 100, captureLocalTime: CaptureLocalTime(seconds: 50), isVideo: true
            ),
        ])
        #expect(await coordinator.dequeueMaterializationSubmissions().map(\.id) == [id])

        let seeds = [
            EnrichmentCoordinator.DeviceStagingSeed(
                id: id, sourceSize: 100, captureLocalTime: CaptureLocalTime(seconds: 50), isVideo: true
            ),
        ]
        await coordinator.stageDevice(seeds)

        let state = await coordinator.workStateSnapshot()
        #expect(state.materializationInFlight == 1)
        #expect(state.materializationPending == 0, "the seed already in flight is not demanded twice")
        #expect(state.deviceSeedsQueued == 0)
    }

    // Validates: ENR-008, ENR-009, ENR-011
    @Test func ejectDrainIgnoresPureInteractivePreviewTraffic() async throws {
        let store = makeTestStore(location: .inMemory)
        let executor = HeldMaterializationExecutor()
        let materializer = MaterializationCoordinator(
            store: store,
            executor: { request, _ in await executor.run(request.id.fileURL) },
            volumeCapacity: ampleVolumeCapacity,
            status: { _ in .dataless }
        )
        await materializer.start()

        let rootPath = LibraryRootPath(rawValue: "/library")
        let previewID = MediaAssetID(
            libraryRootPath: rootPath,
            relativePath: MediaRelativePath(rawValue: "preview.jpg")
        )
        let previewTask = Task {
            await materializer.materialize(
                MaterializationCoordinator.Request(
                    id: previewID, sourceSize: 100, isVideo: false, priority: .interactive
                )
            )
        }
        try await executor.waitForStarts(1)

        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: MediaEnricher { _, _, _, _, _, _ in .transient },
            materializationRequester: materializer
        )

        // The drain returns while the interactive request is still held: had it waited on
        // interactive traffic, it would not return until that request ended.
        await coordinator.drainWork(under: rootPath)
        #expect(await executor.startedCount() == 1)
        #expect(await materializer.stateSnapshot().inFlight == 1)

        previewTask.cancel()
        _ = await previewTask.value
        await materializer.shutdown()
    }

    /// `start()` returns subscribed: a Store change committed the moment it returns wakes
    /// the coordinator, with no other signal to fall back on. The first pass found an empty
    /// catalog, so only the change notification can bring the new row to the enricher.
    @Test func aChangeCommittedAsStartReturnsWakesTheCoordinator() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = makeTestStore(location: .inMemory, scanner: fixedScanner(["a.jpg"]))
        try await store.start(scansSavedLibraries: false)
        let recorder = ScopeRecorder()
        let digest = try #require(ContentDigest(data: Data(repeating: 7, count: ContentDigest.byteCount)))
        let enricher = MediaEnricher { id, _, size, mtime, scope, _ in
            await recorder.record(name: id.relativePath.rawValue, scope: scope)
            return .complete(EnrichmentResult(
                id: id,
                metadata: EnrichedMetadata(metadata: AssetMetadata(), kind: nil, format: nil),
                rendering: EnrichedRendering(thumbnailPath: "t.jpg"),
                sourceSize: size,
                sourceMTimeSeconds: mtime,
                contentHash: digest
            ))
        }
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: enricher,
            originalStatus: { _ in .materialized }
        )

        await coordinator.start()
        try await store.addLibrary(url: root)

        try await recorder.waitFor(name: "a.jpg", count: 1)
        await coordinator.shutdown()
    }

    // Validates: ENR-013, ENR-022
    /// `EnrichWork.scope` is the value the Store's claim decided
    /// (`ClaimedEnrichmentCandidate.scope`), not one the coordinator re-derives from its own
    /// notion of root kind — a second owner of the same fact, able to disagree. A library
    /// row is read for every product at once; a card row gets metadata and a provisional
    /// thumbnail first, and its rendering and digest in a pass of its own, once the card has
    /// no row left needing metadata (ADR 0009, ADR 0018).
    @Test func aCardIsRenderedAndHashedInItsOwnPassAfterItsMetadata() async throws {
        let temp = try makeTestDirectory()
        let fixedRoot = temp.appending(path: "Pictures", directoryHint: .isDirectory)
        let removableRoot = temp.appending(path: "Card", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: fixedRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: removableRoot, withIntermediateDirectories: true)
        let removableRawPath = try CatalogPath.normalizedDirectoryPath(for: removableRoot).rawValue
        let scanner = CatalogScanner { rootPath, _, batchHandler in
            let name = rootPath.rawValue == removableRawPath ? "card.jpg" : "fixed.jpg"
            let file = ScannedMediaFile(
                relativePath: MediaRelativePath(rawValue: name),
                name: name,
                contentTypeIdentifier: "public.jpeg",
                byteSize: 100,
                createdAt: Date(timeIntervalSince1970: 1000),
                contentModifiedAt: Date(timeIntervalSince1970: 1000)
            )
            try await batchHandler([file])
            return .mediaOnly([file.relativePath])
        }
        let store = makeTestStore(location: .inMemory, scanner: scanner, scanCadence: .milliseconds(10))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: fixedRoot)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 1 }
        try await store.attachRemovableVolume(
            mountURL: removableRoot,
            identity: .volume(uuid: "card-hash-pass"),
            displayName: "Card",
            isEjectable: false,
            capabilities: .unknown
        )
        _ = try await waitForCatalogStoreState(store) { snapshot in
            !snapshot.isScanning
                && snapshot.removableSources.first?.path.rawValue == removableRawPath
                && snapshot.removableSources.first?.availability == .available
        }

        let recorder = ScopeRecorder()
        let digest = try #require(ContentDigest(data: Data(repeating: 7, count: ContentDigest.byteCount)))
        let enricher = MediaEnricher { id, access, size, mtime, scope, _ in
            let url = access.localURL ?? id.fileURL
            await recorder.record(name: url.lastPathComponent, scope: scope)
            if scope == .hash {
                return .hashed(ContentHashResult(id: id, contentHash: digest, sourceSize: size, sourceMTimeSeconds: mtime))
            }
            return .complete(
                EnrichmentResult(
                    id: id,
                    metadata: scope.contains(.metadata) ? EnrichedMetadata(metadata: AssetMetadata(), kind: nil, format: nil) : nil,
                    rendering: scope.contains(.rendering) ? EnrichedRendering(thumbnailPath: "t.jpg") : nil,
                    sourceSize: size,
                    sourceMTimeSeconds: mtime,
                    contentHash: scope.contains(.hash) ? digest : nil
                )
            )
        }
        let coordinator = EnrichmentCoordinator(
            store: store,
            enricher: enricher,
            originalStatus: { _ in .materialized }
        )
        await coordinator.start()

        try await recorder.waitFor(name: "card.jpg", count: 2)
        let cardID = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: removableRawPath),
            relativePath: MediaRelativePath(rawValue: "card.jpg")
        )
        try await waitUntil {
            let card = try await store.windowReads.mediaAssets(for: [cardID])[cardID]
            return card?.hashStale == false && card?.renderingStale == false
        }
        await coordinator.shutdown()

        #expect(await recorder.scopes(name: "fixed.jpg") == [[.metadata, .rendering, .hash]])
        #expect(await recorder.scopes(name: "card.jpg") == [[.metadata, .provisionalThumbnail], [.rendering, .hash]])
    }
}

private actor ScopeRecorder {
    private var scopesByName: [String: [EnrichmentScope]] = [:]

    func record(name: String, scope: EnrichmentScope) {
        scopesByName[name, default: []].append(scope)
    }

    func scopes(name: String) -> [EnrichmentScope] {
        scopesByName[name] ?? []
    }

    func waitFor(name: String, count: Int) async throws {
        try await waitUntil { (scopesByName[name]?.count ?? 0) >= count }
    }
}

// MARK: - Helpers

func fixedScanner(_ relativeNames: [String]) -> CatalogScanner {
    fixedScanner(relativeNames.map { ($0, 100, "public.jpeg") })
}

func fixedScanner(_ files: [(relativeName: String, byteSize: Int64)]) -> CatalogScanner {
    fixedScanner(files.map { ($0.relativeName, $0.byteSize, "public.jpeg") })
}

func fixedScanner(
    _ files: [(relativeName: String, byteSize: Int64, contentTypeIdentifier: String)]
) -> CatalogScanner {
    CatalogScanner { _, _, batchHandler in
        let scanned = files.map { file in
            ScannedMediaFile(
                relativePath: MediaRelativePath(rawValue: file.relativeName),
                name: file.relativeName,
                contentTypeIdentifier: file.contentTypeIdentifier,
                byteSize: file.byteSize,
                createdAt: nil,
                contentModifiedAt: Date(timeIntervalSince1970: 1000)
            )
        }
        try await batchHandler(scanned)
        return .mediaOnly(Set(files.map { MediaRelativePath(rawValue: $0.relativeName) }))
    }
}

private func deviceStagingSeed(
    rootPath: LibraryRootPath,
    relativePath: String,
    captureSeconds: TimeInterval,
    isVideo: Bool
) -> EnrichmentCoordinator.DeviceStagingSeed {
    EnrichmentCoordinator.DeviceStagingSeed(
        id: MediaAssetID(
            libraryRootPath: rootPath,
            relativePath: MediaRelativePath(rawValue: relativePath)
        ),
        sourceSize: 100,
        captureLocalTime: CaptureLocalTime(seconds: captureSeconds),
        isVideo: isVideo
    )
}

private actor AttemptCounter {
    private(set) var total = 0

    func next() -> Int {
        defer { total += 1 }
        return total
    }
}

private actor HeldMaterializationExecutor {
    private var starts = 0

    func run(_ url: URL) async -> MaterializationResult {
        _ = url
        starts += 1
        await suspendUntilCancelled()
        return .cancelled
    }

    func waitForStarts(_ expected: Int) async throws {
        try await waitUntil { startedCount() >= expected }
    }

    func startedCount() -> Int {
        starts
    }
}

private actor BlockingEnrichment {
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    nonisolated func enricher() -> MediaEnricher {
        MediaEnricher { _, _, _, _, _, _ in
            await self.waitUntilReleased()
            return .transient
        }
    }

    func waitForStarted() async {
        if started {
            return
        }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
            resumeStartWaiters()
        }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    private func waitUntilReleased() async {
        started = true
        resumeStartWaiters()
        if released {
            return
        }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    private func resumeStartWaiters() {
        guard started else {
            return
        }
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private actor CountingBlockingEnrichment {
    private var startedPaths: [String] = []
    private var released = false
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    nonisolated func enricher() -> MediaEnricher {
        MediaEnricher { id, _, _, _, _, _ in
            await self.markStarted(id.relativePath.rawValue)
            await self.waitUntilReleased()
            return .transient
        }
    }

    func startedRelativePaths() -> [String] {
        startedPaths
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func markStarted(_ relativePath: String) {
        startedPaths.append(relativePath)
        resumeCountWaiters()
    }

    func waitForStartedCount(_ expected: Int) async {
        if startedPaths.count >= expected {
            return
        }
        await withCheckedContinuation { continuation in
            countWaiters.append((expected, continuation))
            resumeCountWaiters()
        }
    }

    private func waitUntilReleased() async {
        if released {
            return
        }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    private func resumeCountWaiters() {
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in countWaiters {
            if startedPaths.count >= waiter.0 {
                waiter.1.resume()
            } else {
                remaining.append(waiter)
            }
        }
        countWaiters = remaining
    }
}

private func visibleLifecycleCoordinator(
    store: CatalogStore
) -> EnrichmentCoordinator {
    EnrichmentCoordinator(
        store: store,
        enricher: visibleLifecycleEnricher(),
        materialize: { _ in .testMaterialized },
        originalStatus: { _ in .materialized },
        enrichConcurrency: 2,
        claimBatchSize: 2
    )
}

private func visibleLifecycleEnricher() -> MediaEnricher {
    MediaEnricher { id, _, size, mtime, _, _ in
        .complete(
            EnrichmentResult(
                id: id,
                metadata: AssetMetadata(),
                thumbnailPath: "thumb-\(id.relativePath.rawValue)",
                sourceSize: size,
                sourceMTimeSeconds: mtime,
                contentHash: .empty
            )
        )
    }
}

private extension Result where Failure == EnrichmentAdmissionPolicy.Rejection {
    var isSuccess: Bool {
        if case .success = self {
            return true
        }
        return false
    }

    var rejection: EnrichmentAdmissionPolicy.Rejection? {
        if case let .failure(reason) = self {
            return reason
        }
        return nil
    }
}

/// Holds each enrichment until its path is released, so a test decides exactly which
/// slot frees when.
private actor PathGateEnrichment {
    private var startedPaths: [String] = []
    private var releasedPaths: Set<String> = []
    private var releasedAll = false
    private var pathWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    nonisolated func enricher() -> MediaEnricher {
        MediaEnricher { id, _, _, _, _, _ in
            await self.run(id.relativePath.rawValue)
            return .transient
        }
    }

    func startedRelativePaths() -> [String] {
        startedPaths
    }

    func release(_ path: String) {
        releasedPaths.insert(path)
        for waiter in pathWaiters.removeValue(forKey: path) ?? [] {
            waiter.resume()
        }
    }

    func releaseAll() {
        releasedAll = true
        let waiters = pathWaiters.values.flatMap(\.self)
        pathWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForStartedCount(_ expected: Int) async {
        if startedPaths.count >= expected {
            return
        }
        await withCheckedContinuation { continuation in
            countWaiters.append((expected, continuation))
        }
    }

    private func run(_ path: String) async {
        startedPaths.append(path)
        let ready = countWaiters.filter { startedPaths.count >= $0.0 }
        countWaiters.removeAll { startedPaths.count >= $0.0 }
        for waiter in ready {
            waiter.1.resume()
        }
        guard !releasedAll, !releasedPaths.contains(path) else {
            return
        }
        await withCheckedContinuation { continuation in
            pathWaiters[path, default: []].append(continuation)
        }
    }
}
