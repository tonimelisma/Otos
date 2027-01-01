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
        #expect(try await library.store.windowReads.rawVersionWishes().isEmpty)
        await library.close()
    }

    // Validates: ARC-075
    /// A cropped RAW is developed whole, with its own light, and its conversion takes the crop as
    /// any file of the photo does: it can still be changed on either.
    @Test func aCroppedRAWIsDevelopedWholeAndItsConversionTakesTheCrop() async throws {
        let developed = Mutex<[EditRecipe]>([])
        let library = try await Library.make(["a/DSC1.ARW"]) { raw, recipe, format, url in
            developed.withLock { $0.append(recipe) }
            try await Library.still(raw, recipe, format, url)
        }
        let raw = library.id("a/DSC1.ARW"), converted = library.id("a/DSC1 (Otos).heic")
        let asset = try #require(try await library.store.windowReads.mediaAssets(for: [raw])[raw])
        // The square the stand-in converter writes.
        _ = await library.store.applyEnrichmentBatch([EnrichmentResult(
            id: raw, metadata: AssetMetadata(timestamps: [], pixelWidth: 4000, pixelHeight: 4000), enrichedKind: .raw,
            thumbnailPath: nil, sourceSize: asset.byteSize,
            sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt), contentHash: nil
        )])
        var light = EditRecipe.neutral
        light.exposure = 0.5
        var cropped = light
        cropped.crop = EditCrop(left: 0.1, top: 0.1, width: 0.5, height: 0.5)
        _ = try await library.store.setEditRecipe(cropped, for: raw)

        let outcome = try await library.run([raw], .init(converts: .heif, keeps: .all))
        await library.store.photosSettled()

        #expect(outcome.converted == 1)
        #expect(developed.withLock { $0 } == [light])
        let edit = try await library.store.windowReads.renderingEdit(for: converted)
        #expect(edit.recipe.crop == cropped.crop)
        #expect(edit.recipe.exposure == 0, "the light is in the picture already")
        await library.close()
    }

    // Validates: MED-008
    /// The conversion is the file its photo shows from the moment it lands, so it lands with the
    /// thumbnail the photo had, and its own rendering stays owed. A photo with none lands too.
    @Test(arguments: ["a/DSC1.ARW", "a/DSC1.JPG", nil])
    func aConversionLandsWithItsPhotosThumbnail(ofFile file: String?) async throws {
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC1.JPG"])
        let directory = try #require(library.store.thumbnailDirectory)
        if let file {
            try await library.giveThumbnail(library.id(file))
        }
        let converted = library.id("a/DSC1 (Otos).heic")

        let outcome = try await library.run([library.id("a/DSC1.ARW")], .init(converts: .heif, keeps: .all))

        #expect(outcome.converted == 1)
        let asset = try #require(try await library.store.windowReads.mediaAssets(for: [converted])[converted])
        #expect(asset.thumbnailPath == file.map { _ in ThumbnailStore.relativeName(for: converted) })
        #expect(asset.needsEnrichment(.products), "its own rendering is still made")
        if let file {
            let carried = try Data(contentsOf: ThumbnailStore.url(for: ThumbnailStore.relativeName(for: converted), in: directory))
            let shown = try Data(contentsOf: ThumbnailStore.url(for: ThumbnailStore.relativeName(for: library.id(file)), in: directory))
            #expect(carried == shown)
        }
        await library.close()
    }

    // Validates: MED-008
    /// A thumbnail that cannot be carried holds nothing back: the conversion lands without one.
    @Test func aConversionLandsWhenItsPhotosThumbnailCannotBeCopied() async throws {
        let library = try await Library.make(["a/DSC1.ARW"])
        let raw = library.id("a/DSC1.ARW"), converted = library.id("a/DSC1 (Otos).heic")
        let directory = try #require(library.store.thumbnailDirectory)
        try await library.giveThumbnail(raw)
        try FileManager.default.removeItem(at: ThumbnailStore.url(for: ThumbnailStore.relativeName(for: raw), in: directory))

        let outcome = try await library.run([raw], .init(converts: .heif, keeps: .all))

        #expect(outcome.converted == 1)
        #expect(outcome.failures.isEmpty)
        let asset = try #require(try await library.store.windowReads.mediaAssets(for: [converted])[converted])
        #expect(asset.thumbnailPath == nil)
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

    // Validates: ENR-033, MED-008
    /// No description may start from the first RAW's develop to the last one's, the change from
    /// one to the next included, and one may again once they are converted or paused.
    @Test func descriptionsWaitWhileRAWsAreConverted() async throws {
        let room = BackgroundRoom()
        let duringConversions = Mutex<[BackgroundHold?]>([])
        let changes = Mutex(0)
        let observation = room.observe { changes.withLock { $0 += 1 } }
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC2.ARW", "a/DSC3.ARW", "a/DSC4.ARW", "a/DSC5.ARW"], room: room) {
            let hold = room.hold(for: .description)
            duringConversions.withLock { $0.append(hold) }
            try await Library.still($0, $1, $2, $3)
        }
        #expect(room.hold(for: .description) == nil)
        let outcome = try await library.run((1 ... 5).map { library.id("a/DSC\($0).ARW") }, .init(converts: .heif, keeps: .all))
        #expect(outcome.converted == 5)
        #expect(duringConversions.withLock { $0 } == Array(repeating: .rawConversion, count: 5))
        // The room tells its observers once it has changed, so the last report is waited for too.
        try await waitUntil { room.hold(for: .description) == nil && changes.withLock { $0 } >= 2 }
        #expect(changes.withLock { $0 } == 2, "held once and let go once, never between two RAWs")
        observation.end()
        await library.close()
    }

    // Validates: ENR-033
    /// Letting go of versions develops nothing, so no description waits for it.
    @Test func lettingGoOfVersionsHoldsNoDescription() async throws {
        let room = BackgroundRoom()
        let changes = Mutex(0)
        let observation = room.observe { changes.withLock { $0 += 1 } }
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC1.JPG"], room: room)
        _ = try await library.run([library.id("a/DSC1.ARW")], .init(converts: nil, keeps: .processed))
        #expect(changes.withLock { $0 } == 0)
        observation.end()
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
        try await library.store.beginRawVersionImport(batch, .init(converts: .heif, keeps: .processed))
        try await library.landAsImported(batch, ["a/DSC1.ARW", "a/DSC2.ARW", "a/DSC2.JPG"])
        try await library.store.endRawVersionImport(batch)
        await library.coordinator.start()
        let outcome = try #require(await library.nextOutcome())
        #expect(outcome.importBatch == batch)
        #expect(outcome.converted == 2)
        #expect(Set(outcome.trashed) == [library.id("a/DSC1.ARW"), library.id("a/DSC2.ARW"), library.id("a/DSC2.JPG")])
        await library.close()
    }

    // Validates: MED-007
    /// A RAW is converted as soon as its copy lands, while its bytes are here, and nothing is
    /// let go until every copy of its import has: the camera's file may still be on its way.
    @Test func aRawIsConvertedWhileItsImportCopiesAndLetGoOnceTheCopiesAreDone() async throws {
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC1.JPG"])
        let raw = library.id("a/DSC1.ARW"), camera = library.id("a/DSC1.JPG")
        let batch = ImportBatchID()
        try await library.store.beginRawVersionImport(batch, .init(converts: .heif, keeps: .processed))
        try await library.landAsImported(batch, ["a/DSC1.ARW"])
        await library.coordinator.start()
        let converted = await library.nextConverted()
        #expect(converted == 1, "converted before the import's copies are done")
        #expect(try library.files() == ["DSC1 (Otos).heic", "DSC1.ARW", "DSC1.JPG"])
        #expect(try await library.pending().isEmpty, "nothing is let go while the import copies")

        try await library.landAsImported(batch, ["a/DSC1.JPG"])
        try await library.store.endRawVersionImport(batch)
        library.coordinator.kick()
        let outcome = try #require(await library.nextOutcome())
        #expect(outcome.converted == 1)
        #expect(Set(outcome.trashed) == [raw, camera])
        #expect(try library.files() == ["DSC1 (Otos).heic", "DSC1.ARW", "DSC1.JPG"], "converted once")
        await library.close()
    }

    // Validates: MED-008
    /// An import a crash ended is ended by the next launch's recovery: what it copied is
    /// converted, and its versions let go, as if it had finished.
    @Test func anImportACrashEndedIsFinishedAtTheNextLaunch() async throws {
        let batch = ImportBatchID()
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC1.JPG"])
        try await library.store.beginRawVersionImport(batch, .init(converts: .heif, keeps: .processed))
        try await library.landAsImported(batch, ["a/DSC1.ARW", "a/DSC1.JPG"])
        await MediaImportRecovery(store: library.store, materializationRequester: nil).run()
        await library.coordinator.start()
        let outcome = try #require(await library.nextOutcome())
        #expect(outcome.converted == 1)
        #expect(Set(outcome.trashed) == [library.id("a/DSC1.ARW"), library.id("a/DSC1.JPG")])
        await library.close()
    }

    // Validates: MED-008
    /// Pause leaves the photo being developed, and every one after it, as it was, and keeps
    /// what was wished for them through a relaunch; Resume converts them.
    @Test func aPauseKeepsTheWishesAndResumeFinishesThem() async throws {
        let (developing, began) = AsyncStream<Void>.makeStream()
        let (release, go) = AsyncStream<Void>.makeStream()
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC2.ARW"]) { raw, recipe, format, url in
            began.yield()
            for await _ in release {
                break
            }
            try await Library.still(raw, recipe, format, url)
        }
        let first = library.id("a/DSC1.ARW"), second = library.id("a/DSC2.ARW")
        try await library.request([first, second], .init(converts: .heif, keeps: .all))
        await library.coordinator.start()
        for await _ in developing {
            break
        }
        await library.coordinator.pause()
        go.finish()
        #expect(await library.nextProgress { $0.paused == 2 } != nil)
        #expect(try library.files() == ["DSC1.ARW", "DSC2.ARW"])
        let wishes = try await library.store.windowReads.rawVersionWishes()
        let wished = Set(wishes.map(\.raw))
        let allPaused = wishes.allSatisfy(\.paused)
        #expect(wished == [first, second])
        #expect(allPaused)
        await library.coordinator.shutdown()

        let relaunched = library.relaunched()
        await relaunched.coordinator.start()
        #expect(await relaunched.nextProgress { $0.paused == 2 } != nil, "a relaunch leaves a pause as it is")
        #expect(try relaunched.files() == ["DSC1.ARW", "DSC2.ARW"])
        await relaunched.coordinator.resume()
        let outcome = try #require(await relaunched.nextOutcome())
        #expect(outcome.converted == 2)
        #expect(try relaunched.files() == ["DSC1 (Otos).heic", "DSC1.ARW", "DSC2 (Otos).heic", "DSC2.ARW"])
        #expect(try await relaunched.store.windowReads.rawVersionWishes().isEmpty)
        await relaunched.close()
    }

    // Validates: MED-011
    /// A RAW downloaded to be converted leaves this Mac again once its photo is decided and its
    /// preview is settled, so no more are here than are worked on; one that was here stays.
    @Test func aRawDownloadedToBeConvertedLeavesAgain() async throws {
        let cloud = CloudOriginals(["DSC1.ARW", "DSC2.ARW", "DSC3.ARW", "DSC4.ARW", "DSC5.ARW", "DSC6.ARW"])
        let names = (1 ... 7).map { "a/DSC\($0).ARW" }
        let library = try await Library.make(names, cloud: cloud)
        try await library.enrichmentIsDone()
        let outcome = try await library.run(names.map(library.id), .init(converts: .heif, keeps: .all))
        #expect(outcome.converted == 7)
        let seen = cloud.seen.withLock { $0 }
        #expect(seen.evicted.sorted() == ["DSC1.ARW", "DSC2.ARW", "DSC3.ARW", "DSC4.ARW", "DSC5.ARW", "DSC6.ARW"])
        #expect(seen.mostHere <= RawVersionCoordinator.inFlight)
        #expect(seen.evictedBeforePreview.isEmpty)
        #expect(try library.files().count == 14, "every RAW is still in the library")
        await library.close()
    }

    // Validates: MED-011
    /// A RAW a program still has open is asked for again after the next photo.
    @Test func aBusyRawLeavesAfterTheNextPhoto() async throws {
        let cloud = CloudOriginals(["DSC1.ARW"], busyOnce: ["DSC1.ARW"])
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC2.ARW"], cloud: cloud)
        try await library.enrichmentIsDone()
        _ = try await library.run([library.id("a/DSC1.ARW")], .init(converts: .heif, keeps: .all))
        #expect(cloud.seen.withLock { $0.evicted } == [])
        try await library.request([library.id("a/DSC2.ARW")], .init(converts: .heif, keeps: .all))
        library.coordinator.kick()
        _ = try #require(await library.nextOutcome())
        #expect(cloud.seen.withLock { $0.evicted } == ["DSC1.ARW"])
        await library.close()
    }

    // Validates: MED-011
    /// A RAW on its way to the Trash keeps its bytes, which the Trash needs, and one that still
    /// owes enrichment work keeps them for it.
    @Test func aRawStillNeededIsNotEvicted() async throws {
        let trashed = CloudOriginals(["DSC1.ARW"])
        let one = try await Library.make(["a/DSC1.ARW"], cloud: trashed)
        try await one.enrichmentIsDone()
        #expect(try await one.run([one.id("a/DSC1.ARW")], .init(converts: .heif, keeps: .processed)).trashed == [one.id("a/DSC1.ARW")])
        #expect(trashed.seen.withLock { $0.evicted } == [])
        await one.close()

        let owing = CloudOriginals(["DSC1.ARW"])
        let other = try await Library.make(["a/DSC1.ARW"], cloud: owing)
        #expect(try await other.run([other.id("a/DSC1.ARW")], .init(converts: .heif, keeps: .all)).converted == 1)
        #expect(owing.seen.withLock { $0.evicted } == [])
        await other.close()
    }

    // Validates: MED-011
    /// A disk with no room for the next RAW pauses the queue with every wish kept, before
    /// anything is downloaded; Resume goes on once there is room.
    @Test func aFullDiskPausesTheQueueAndKeepsEveryWish() async throws {
        let room = Mutex(FreeSpaceFloor.bytes)
        let cloud = CloudOriginals(["DSC1.ARW", "DSC2.ARW"])
        let library = try await Library.make(
            ["a/DSC1.ARW", "a/DSC2.ARW"], cloud: cloud, volumeCapacity: { _ in room.withLock { $0 } }
        )
        try await library.enrichmentIsDone()
        try await library.request([library.id("a/DSC1.ARW"), library.id("a/DSC2.ARW")], .init(converts: .heif, keeps: .processed))
        await library.coordinator.start()
        var paused: RawVersionCoordinator.Progress?
        waiting: for await event in library.coordinator.events {
            switch event {
            case let .progress(progress?) where progress.paused == 2:
                paused = progress
                break waiting
            case .finished: break waiting
            default: break
            }
        }
        try #require(paused?.pausedForSpace == true, "the photos were given up instead")
        #expect(cloud.seen.withLock { $0.mostHere } == 0)
        #expect(try library.files() == ["DSC1.ARW", "DSC2.ARW"])

        room.withLock { $0 = .max / 2 }
        await library.coordinator.resume()
        let outcome = try #require(await library.nextOutcome())
        #expect(outcome.converted == 2)
        #expect(outcome.failures.isEmpty)
        await library.close()
    }

    // Validates: MED-008
    /// A wish replaced by a choice that changes nothing ends: the photo stays as it is.
    @Test func aWishThatChangesNothingEndsAndLeavesThePhoto() async throws {
        let library = try await Library.make(["a/DSC1.ARW", "a/DSC1.JPG"])
        let raw = library.id("a/DSC1.ARW")
        try await library.request([raw], .init(converts: .heif, keeps: .processed))
        await library.coordinator.pause()
        try await library.request([raw], .init(converts: nil, keeps: .all))
        await library.coordinator.start()
        let outcome = try #require(await library.nextOutcome())
        #expect(outcome.converted == 0)
        #expect(outcome.trashed.isEmpty)
        #expect(try library.files() == ["DSC1.ARW", "DSC1.JPG"])
        #expect(try await library.store.windowReads.rawVersionWishes().isEmpty)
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
    /// A card is erased as its copies are proven, while its RAWs are still converted: a photo
    /// that could not be converted keeps every file in the library, and what the library let go
    /// is known the next time the card comes.
    @Test func aCardIsErasedWhileItsRawsAreStillConverted() async throws {
        let (release, go) = AsyncStream<Void>.makeStream()
        let library = try await Library.make(["a/old.jpg"]) { raw, recipe, format, url in
            for await _ in release {
                break
            }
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
        #expect(erase?.deletedCount == 3, "erased before any conversion is done")
        #expect(erase?.failedCount == 0)
        #expect(try card.files().isEmpty)

        go.finish()
        let outcome = try #require(await library.nextOutcome())
        #expect(outcome.converted == 1)
        let failed = outcome.failures.keys.map(\.relativePath.rawValue)
        #expect(failed == ["DSC2.ARW"])
        #expect(try await library.pending() == [library.id("DSC1.ARW"), library.id("DSC1.JPG")])
        #expect(FileManager.default.fileExists(atPath: library.id("DSC2.ARW").fileURL.path))
        let again = try #require(try await library.store.windowReads.importPlanningSnapshot(
            source: card.root, destination: library.root, policy: card.policy, generation: 2
        ))
        #expect(again.letGo.map(\.relativePath.rawValue).sorted() == ["DSC1.ARW", "DSC1.JPG"])
        await library.close()
    }

    // Validates: MED-008
    /// Cancelling an import stops its copies; what it already copied keeps its wish and is
    /// converted.
    @Test func aCancelledImportKeepsTheWishesOfWhatItCopied() async throws {
        let (developing, began) = AsyncStream<Void>.makeStream()
        let (release, go) = AsyncStream<Void>.makeStream()
        let library = try await Library.make(["a/old.jpg"]) { raw, recipe, format, url in
            began.yield()
            for await _ in release {
                break
            }
            try await Library.still(raw, recipe, format, url)
        }
        let card = try await library.card(["DSC1.ARW"])
        await library.coordinator.start()
        async let result = card.run(card.executor, .init(converts: .heif, keeps: .all))
        for await _ in developing {
            break
        }
        card.executor.cancel()
        _ = await result
        go.finish()
        let outcome = try #require(await library.nextOutcome())
        #expect(outcome.converted == 1)
        #expect(FileManager.default.fileExists(atPath: library.id("DSC1 (Otos).heic").fileURL.path))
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
    let databaseURL: URL

    static func make(
        _ files: [String], room: BackgroundRoom = BackgroundRoom(),
        cloud: CloudOriginals = CloudOriginals([]),
        convert: @escaping RawVersionCoordinator.Converter = Library.still,
        volumeCapacity: @escaping VolumeCapacityReader = ampleVolumeCapacity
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
            materialization: cloud,
            volumeCapacity: volumeCapacity,
            convert: convert,
            readAuto: { _ in nil },
            refreshPreview: { cloud.previewed($0) },
            evict: { await cloud.evict($0) },
            room: room,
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

    /// A stored thumbnail for `id`, as enrichment makes one.
    func giveThumbnail(_ id: MediaAssetID) async throws {
        let directory = try #require(store.thumbnailDirectory)
        let image = try #require(gradientImage(width: 48, height: 32))
        let thumbnail = try await ThumbnailStore.offThePool {
            try ThumbnailStore.stage(image, finalRelativeName: ThumbnailStore.relativeName(for: id), in: directory)
        }
        let asset = try #require(try await store.windowReads.mediaAssets(for: [id])[id])
        let outcome = await store.applyEnrichmentBatch([EnrichmentResult(
            id: id, metadata: nil,
            rendering: EnrichedRendering(thumbnailPath: thumbnail.finalRelativePath, generatedThumbnail: thumbnail),
            sourceSize: asset.byteSize, sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt), contentHash: nil
        )])
        #expect(outcome == .applied(count: 1))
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
        try await store.wishRawVersions(raws, choice, trashBatch: MediaTrashBatchID())
    }

    /// Marks `paths` as `batch` brought them in, and writes each RAW's wish as an import's
    /// settle does.
    func landAsImported(_ batch: ImportBatchID, _ paths: [String]) async throws {
        try await write { db in
            for path in paths {
                try db.execute(
                    sql: "UPDATE media_asset SET import_batch_unix_ms = ? WHERE relative_path = ?",
                    arguments: [batch.unixMilliseconds, path]
                )
                let rootID = try #require(
                    try Int64.fetchOne(db, sql: "SELECT library_root_id FROM media_asset WHERE relative_path = ?", arguments: [path])
                )
                try RawVersionSQL.wishImported(AssetKey(rootID: rootID, path: MediaRelativePath(rawValue: path)), batch: batch, db: db)
            }
        }
    }

    /// The same catalog with a queue of its own, as the next launch has.
    func relaunched() -> Library {
        Library(
            store: store,
            coordinator: RawVersionCoordinator(
                store: store, materialization: CloudOriginals([]), volumeCapacity: ampleVolumeCapacity,
                convert: Library.still, readAuto: { _ in nil }, refreshPreview: { _ in }, evict: { _ in .notAllowed }, trashKick: {}
            ),
            root: root,
            databaseURL: databaseURL
        )
    }

    /// How many photos the queue has finished, once its progress says one is.
    func nextConverted() async -> Int? {
        await nextProgress { $0.finished > 0 }?.finished
    }

    func nextProgress(where matches: (RawVersionCoordinator.Progress) -> Bool) async -> RawVersionCoordinator.Progress? {
        for await event in coordinator.events {
            if case let .progress(progress?) = event, matches(progress) {
                return progress
            }
        }
        return nil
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

    /// Every photo has all its products, as a library Otos has read has.
    func enrichmentIsDone() async throws {
        try await write { db in
            try db.execute(sql: """
            UPDATE media_asset SET
                metadata_source_size = byte_size, metadata_source_mtime = CAST(content_modified_at_unix AS INTEGER),
                rendered_source_size = byte_size, rendered_source_mtime = CAST(content_modified_at_unix AS INTEGER),
                content_sha1 = randomblob(20),
                content_hash_source_size = byte_size, content_hash_source_mtime = CAST(content_modified_at_unix AS INTEGER)
            """)
        }
    }

    func close() async {
        await coordinator.shutdown()
    }
}

/// Originals of which some are in the cloud alone until asked for, by file name.
private final nonisolated class CloudOriginals: MaterializationRequesting {
    struct Seen {
        var cloudOnly: Set<String>
        var busyOnce: Set<String>
        var here: Set<String> = []
        var mostHere = 0
        var previewed: Set<String> = []
        var evicted: [String] = []
        var evictedBeforePreview: [String] = []
    }

    let seen: Mutex<Seen>

    init(_ cloudOnly: Set<String>, busyOnce: Set<String> = []) {
        seen = Mutex(Seen(cloudOnly: cloudOnly, busyOnce: busyOnce))
    }

    func previewed(_ id: MediaAssetID) {
        _ = seen.withLock { $0.previewed.insert(id.relativePath.fileName) }
    }

    func materialize(_ request: MaterializationCoordinator.Request) async -> MaterializationResult {
        seen.withLock {
            $0.cloudOnly.remove(request.id.relativePath.fileName)
            $0.here.insert(request.id.relativePath.fileName)
            $0.mostHere = max($0.mostHere, $0.here.count)
        }
        return MaterializationResult(outcome: .materialized, rerequestCount: 0, elapsedMs: 0)
    }

    func locality(of id: MediaAssetID) async -> OriginalLocality {
        seen.withLock { $0.cloudOnly.contains(id.relativePath.fileName) } ? .fetchable : .local
    }

    func evict(_ original: DownloadedOriginal) async -> EvictionOutcome {
        let name = original.id.relativePath.fileName
        return seen.withLock {
            guard $0.busyOnce.remove(name) == nil else { return .busy }
            if !$0.previewed.contains(name) {
                $0.evictedBeforePreview.append(name)
            }
            $0.here.remove(name)
            $0.cloudOnly.insert(name)
            $0.evicted.append(name)
            return .evicted
        }
    }
}
