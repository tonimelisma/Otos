import CoreGraphics
import Foundation
import GRDB
@testable import OtosKit
import Synchronization
import Testing
import UniformTypeIdentifiers

/// Converting RAWs and letting go of versions (ADR 0089), over a library of files whose RAW is a
/// stand-in: the converter writes a small still through the app's own writer.
@Suite(.testScope)
struct RawVersionCoordinatorTests {
    // Validates: MED-007
    @Test func theConversionTakesThePlaceOfTheRawAndTheCamerasFile() async throws {
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC1.JPG"])
        let raw = library.id("a/DSC1.ARW"), camera = library.id("a/DSC1.JPG"), converted = library.id("a/DSC1 (Otos).heic")
        let taken = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: taken], ofItemAtPath: raw.fileURL.path)
        _ = try await library.store.setMediaChoice(.liked, for: [raw])

        let outcome = try await library.run([raw], .init(converts: .heif, keeps: .processed))

        #expect(outcome.converted == 1)
        #expect(outcome.failures.isEmpty)
        #expect(Set(outcome.trashed) == [raw, camera])
        #expect(try await library.pending() == [raw, camera])
        let read = try #require(await MediaEnricher.localMetadata(converted.fileURL))
        #expect(read.metadata.isRawConversion == true)
        #expect(try converted.fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == taken)
        let asset = try #require(try await library.store.windowReads.mediaAssets(for: [converted])[converted])
        #expect(asset.mediaChoice == .liked)
        #expect(try await library.store.windowReads.rawVersionRequests().isEmpty)
        await library.close()
    }

    // Validates: APP-119
    /// The queue says which RAWs wait for a conversion: both asked for while they wait, and
    /// none once both are converted. A request that converts nothing is not waiting.
    @Test func theQueueSaysWhichRawsWaitForTheirConversion() async throws {
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC1.JPG", "a/DSC2.ARW", "a/DSC3.ARW", "a/DSC3.JPG"])
        let first = library.id("a/DSC1.ARW"), second = library.id("a/DSC2.ARW"), kept = library.id("a/DSC3.ARW")
        try await library.request([first, second], .init(converts: .heif, keeps: .all))
        try await library.request([kept], .init(converts: nil, keeps: .processed))
        await library.coordinator.start()
        var reported: [Set<MediaAssetID>] = []
        for await event in library.coordinator.events {
            guard case let .waiting(raws) = event else { continue }
            reported.append(raws)
            if raws.isEmpty {
                break
            }
        }
        #expect(reported.first == [first, second])
        #expect(reported.last == [])
        #expect(reported.allSatisfy { !$0.contains(kept) })
        await library.close()
    }

    // Validates: MED-007
    /// A photo that could not be converted keeps every version, and the outcome says which.
    @Test func aFailedConversionKeepsEveryVersion() async throws {
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC1.JPG"]) { _, _, _, _ in throw ImageRenderer.RenderError.unreadable }
        let raw = library.id("a/DSC1.ARW")
        let outcome = try await library.run([raw], .init(converts: .heif, keeps: .processed))
        #expect(outcome.failures == [raw: .undecodable])
        #expect(outcome.trashed.isEmpty)
        #expect(try await library.pending().isEmpty)
        #expect(try library.files() == ["DSC1.ARW", "DSC1.JPG"])
        await library.close()
    }

    // Validates: MED-008
    /// A file already under the conversion's name is another file: it is never replaced.
    @Test func aTakenNameIsLeftAlone() async throws {
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC1 (Otos).jpg"])
        let taken = library.id("a/DSC1 (Otos).jpg").fileURL
        let before = try Data(contentsOf: taken)
        let outcome = try await library.run([library.id("a/DSC1.ARW")], .init(converts: .jpeg, keeps: .all))
        #expect(outcome.converted == 1)
        #expect(try Data(contentsOf: taken) == before)
        #expect(try library.files() == ["DSC1 (Otos 2).jpg", "DSC1 (Otos).jpg", "DSC1.ARW"])
        await library.close()
    }

    // Validates: MED-007
    /// An import decides about the files it brought: a JPEG already there stays.
    @Test func anImportLetsGoOnlyOfWhatItBrought() async throws {
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC1.JPG", "a/DSC2.ARW", "a/DSC2.JPG"])
        let batch = ImportBatchID()
        try await library.write { db in
            try db.execute(
                sql: "UPDATE media_asset SET import_batch_unix_ms = ? WHERE relative_path <> 'a/DSC1.JPG'",
                arguments: [batch.unixMilliseconds]
            )
        }
        try await library.store.beginRawVersionImport(batch, .init(converts: .heif, keeps: .processed))
        await library.coordinator.start()
        let outcome = try #require(await library.coordinator.settleImport(batch))
        #expect(outcome.importBatch == batch)
        #expect(outcome.converted == 2)
        #expect(Set(outcome.trashed) == [library.id("a/DSC1.ARW"), library.id("a/DSC2.ARW"), library.id("a/DSC2.JPG")])
        await library.close()
    }

    // Validates: MED-008
    /// What an earlier run left, its import's copies settled or not, is done at the next launch.
    @Test func anInterruptedImportIsFinishedAtTheNextLaunch() async throws {
        let batch = ImportBatchID()
        let library = try await Library.make(["a/DSC1.ARW"])
        try await library.write { db in
            try db.execute(sql: "UPDATE media_asset SET import_batch_unix_ms = ?", arguments: [batch.unixMilliseconds])
        }
        try await library.store.beginRawVersionImport(batch, .init(converts: .heif, keeps: .all))
        await library.coordinator.start()
        let outcome = await library.nextOutcome()
        #expect(outcome?.converted == 1)
        #expect(try library.files() == ["DSC1 (Otos).heic", "DSC1.ARW"])
        await library.close()
    }

    // Validates: MED-008
    /// A cancel while a photo is developed leaves it, and every photo after it, as it was.
    @Test func aCancelLeavesPhotosNotYetConvertedWhole() async throws {
        let (developing, began) = AsyncStream<Void>.makeStream()
        let (release, go) = AsyncStream<Void>.makeStream()
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC2.ARW"]) { raw, recipe, format, url in
            began.yield()
            for await _ in release {
                break
            }
            try await Library.still(raw, recipe, format, url)
        }
        try await library.request([library.id("a/DSC1.ARW"), library.id("a/DSC2.ARW")], .init(converts: .heif, keeps: .processed))
        await library.coordinator.start()
        for await _ in developing {
            break
        }
        await library.coordinator.cancel()
        go.finish()
        let outcome = await library.nextOutcome()
        #expect(outcome?.stopped == true)
        #expect(outcome?.converted == 0)
        #expect(try library.files() == ["DSC1.ARW", "DSC2.ARW"])
        #expect(try await library.pending().isEmpty)
        await library.close()
    }

    // Validates: MED-008
    /// An import never fails because a photo is being converted: it waits for that one file.
    @Test func anImportWaitsOutAConversionsLease() async throws {
        let library = try await Library.make(["a/DSC1.ARW"])
        let root = library.id("a/DSC1.ARW").libraryRootPath
        guard case let .acquired(lease) = await library.store.acquireNamespaceMutationLease(for: root, owner: .rawConversion) else {
            Issue.record("the conversion got no lease")
            return
        }
        async let asked = library.store.acquireNamespaceMutationLease(for: root, owner: .importPublication)
        _ = await library.store.releaseNamespaceMutationLease(lease)
        guard case let .acquired(second) = await asked else {
            Issue.record("the import was refused")
            return
        }
        #expect(second.owner == .importPublication)
        _ = await library.store.releaseNamespaceMutationLease(second)
        await library.close()
    }

    // Validates: MED-009
    /// A card is erased only once its photos are converted: one that could not be stays on it,
    /// and what the library let go is known the next time the card comes.
    @Test func aCardKeepsAPhotoThatCouldNotBeConverted() async throws {
        let library = try await Library.make(["a/old.jpg"]) { raw, recipe, format, url in
            guard raw.lastPathComponent != "DSC2.ARW" else { throw ImageRenderer.RenderError.unreadable }
            try await Library.still(raw, recipe, format, url)
        }
        let card = try await library.card(["DSC1.ARW", "DSC1.JPG", "DSC2.ARW"])
        await library.coordinator.start()
        let result = await card.run(card.executor, .init(converts: .heif, keeps: .processed))
        guard case let .completed(_, _, erase) = result else {
            Issue.record("the import did not complete: \(result)")
            return
        }
        #expect(erase?.deletedCount == 2)
        #expect(erase?.failedCount == 1)
        #expect(try card.files() == ["DSC2.ARW"])
        #expect(try await library.pending() == [library.id("DSC1.ARW"), library.id("DSC1.JPG")])
        let again = try #require(try await library.store.windowReads.importPlanningSnapshot(
            source: card.root, destination: library.root, policy: card.policy, generation: 2
        ))
        #expect(again.letGo.map(\.relativePath.rawValue).sorted() == ["DSC1.ARW", "DSC1.JPG"])
        await library.close()
    }

    // Validates: MED-009
    /// Cancelling while the card's photos are converted leaves the card and the copies whole.
    @Test func aCancelledImportErasesNothing() async throws {
        let (developing, began) = AsyncStream<Void>.makeStream()
        let (release, go) = AsyncStream<Void>.makeStream()
        let library = try await Library.make(["a/old.jpg"]) { raw, recipe, format, url in
            began.yield()
            for await _ in release {
                break
            }
            try await Library.still(raw, recipe, format, url)
        }
        let card = try await library.card(["DSC1.ARW", "DSC1.JPG"])
        await library.coordinator.start()
        async let result = card.run(card.executor, .init(converts: .heif, keeps: .processed))
        for await _ in developing {
            break
        }
        card.executor.cancel()
        while try await !library.store.windowReads.rawVersionRequests().isEmpty {
            await Task.yield()
        }
        go.finish()
        _ = await result
        #expect(try card.files() == ["DSC1.ARW", "DSC1.JPG"])
        #expect(try await library.pending().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: library.id("DSC1 (Otos).heic").fileURL.path))
        await library.close()
    }
}

/// A card of files planned into the library's top folder under their own names.
private struct Card {
    let root: LibraryRootPath
    let policy: ImportPolicy
    let plan: MediaOperationPlan
    let executor: MediaImportExecutor

    func run(_ executor: MediaImportExecutor, _ choice: RawVersionChoice) async -> MediaImportExecutionResult {
        await executor.execute(
            plan: plan, batch: ImportBatchID(), sourceKind: .removableVolume, sourceDeviceIdentity: .volume(uuid: "raw-card"),
            deleteSourceRequested: true, rawVersions: choice, runID: "raw-versions"
        ) { _ in }
    }

    func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.url.path(percentEncoded: false)).sorted()
    }
}

private struct Library {
    let store: CatalogStore
    let coordinator: RawVersionCoordinator
    let root: LibraryRootPath
    private let databaseURL: URL

    static func make(
        _ files: [String], convert: @escaping RawVersionCoordinator.Converter = Library.still
    ) async throws -> Library {
        let directory = try makeTestDirectory()
        let folder = directory.appending(path: "Pictures", directoryHint: .isDirectory)
        for file in files {
            let url = folder.appending(path: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeCatalogStoreFile(url, contents: file)
        }
        let databaseURL = directory.appending(path: "catalog.sqlite")
        let store = makeTestStore(location: .databaseFile(databaseURL), scanCadence: .milliseconds(10))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: folder)
        let state = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == files.count }
        let coordinator = RawVersionCoordinator(
            store: store,
            materialization: LocalOriginals(),
            volumeCapacity: ampleVolumeCapacity,
            convert: convert,
            readAuto: { _ in nil },
            trashKick: {}
        )
        return try Library(
            store: store, coordinator: coordinator, root: #require(state.testAssets.first?.id.libraryRootPath), databaseURL: databaseURL
        )
    }

    /// A small still in place of the RAW's rendering, written and marked as the app does.
    static func still(_ raw: URL, _: EditRecipe, _ format: RAWHandOffFormat, _ url: URL) async throws {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        try await MediaFileWriter.writeImage(
            #require(context.makeImage()), gain: nil, as: format.type, quality: 0.9, metadataOf: raw,
            removingLocation: false, isRawConversion: true, to: url
        )
    }

    func card(_ files: [String]) async throws -> Card {
        let folder = try makeTestDirectory().appending(path: "Card", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cardRoot = try CatalogPath.normalizedDirectoryPath(for: folder)
        let taken = Date(timeIntervalSince1970: 100)
        let media = try files.map { file in
            let url = folder.appending(path: file)
            try Data(file.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: taken], ofItemAtPath: url.path)
            let relative = MediaRelativePath(rawValue: file)
            return PlanningFileFacts(
                id: MediaAssetID(libraryRootPath: cardRoot, relativePath: relative), sourceURL: url, relativePath: relative,
                byteSize: Int64(file.utf8.count), contentModifiedAt: taken, captureWallCompact: nil, mediaKind: .image,
                fileExtension: relative.fileExtension, companions: []
            )
        }
        var policy = ImportPolicy.from(.default)
        policy.destinationFolderPolicy = .none
        policy.destinationNamePolicy = .original
        try await store.attachRemovableVolume(
            mountURL: folder, identity: .volume(uuid: "raw-card"), displayName: "Card", isEjectable: true, capabilities: .unknown
        )
        let snapshot = ImportPlanningSnapshot(
            generation: 1, sourceRoot: cardRoot, destinationRoot: root, sourceNamespaceRevision: 1, sourceNamingRevision: 0,
            destinationNamespaceRevision: 1, sourceMedia: media, destinationOccupants: [:], policy: policy,
            calendar: Calendar(identifier: .gregorian), timeZone: .gmt, destinationCapabilities: .unknown
        )
        return Card(
            root: cardRoot, policy: policy, plan: MediaTransferPlanner.buildImportPlan(snapshot: snapshot),
            executor: MediaImportExecutor(store: store, volumeCapacity: ampleVolumeCapacity, rawVersions: coordinator)
        )
    }

    func id(_ path: String) -> MediaAssetID {
        MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: path))
    }

    func request(_ raws: [MediaAssetID], _ choice: RawVersionChoice) async throws {
        try await store.requestRawVersions(raws, choice, trashBatch: MediaTrashBatchID())
    }

    func run(_ raws: [MediaAssetID], _ choice: RawVersionChoice) async throws -> RawVersionCoordinator.Outcome {
        try await request(raws, choice)
        await coordinator.start()
        return try #require(await nextOutcome())
    }

    func nextOutcome() async -> RawVersionCoordinator.Outcome? {
        for await event in coordinator.events {
            if case let .finished(outcome) = event {
                return outcome
            }
        }
        return nil
    }

    func pending() async throws -> Set<MediaAssetID> {
        try await Set(store.windowReads.pendingTrashItems().map(\.item.id))
    }

    func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.url.appending(path: "a").path(percentEncoded: false)).sorted()
    }

    func write(_ body: @escaping @Sendable (Database) throws -> Void) async throws {
        let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
        try await queue.write(body)
        try queue.close()
    }

    func close() async {
        await coordinator.shutdown()
    }
}

private struct LocalOriginals: MaterializationRequesting {
    func materialize(_: MaterializationCoordinator.Request) async -> MaterializationResult {
        MaterializationResult(outcome: .refusedReadOnly, rerequestCount: 0, elapsedMs: 0)
    }

    func locality(of _: MediaAssetID) async -> OriginalLocality {
        .local
    }
}
