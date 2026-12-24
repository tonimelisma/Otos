import CryptoKit
import Foundation
import GRDB
@testable import OtosKit
import Testing

/// One framing for one photo (ADR 0095): a crop, a level, a turn or a flip on any file of a photo
/// is every file's that shows the same frame, and light and color stay each file's own.
@Suite(.testScope)
struct PhotoFramingTests {
    private static let landscape = CGSize(width: 6000, height: 4000)
    private static let crop = EditCrop(left: 0.1, top: 0.2, width: 0.5, height: 0.5)

    private static func cropped(_ crop: EditCrop = crop, exposure: Double = 0) -> EditRecipe {
        var recipe = EditRecipe.neutral
        recipe.crop = crop
        recipe.straighten = 1.5
        recipe.exposure = exposure
        return recipe
    }

    // Validates: ARC-075
    /// The camera's still is cropped and brightened: the RAW and the still Otos converted take the crop and
    /// level, and keep their own light. The latest crop is everyone's, whichever file it is made
    /// on, and taking it off takes it off all of them.
    @Test func aCropOnOneFileIsEveryFilesAndLightStaysItsOwn() async throws {
        try await withLibrary(["DSC1.ARW", "DSC1.HIF", "DSC1 (Otos).heic"]) { library in
            try await library.size(["DSC1.ARW", "DSC1.HIF", "DSC1 (Otos).heic"])
            var light = EditRecipe.neutral
            light.contrast = 0.3
            _ = try await library.store.setEditRecipe(light, for: library.id("DSC1.ARW"))

            _ = try await library.store.setEditRecipe(Self.cropped(exposure: 0.7), for: library.id("DSC1.HIF"))
            let raw = try #require(try await library.recipe("DSC1.ARW"))
            #expect(raw.crop == Self.crop)
            #expect(raw.straighten == 1.5)
            #expect(raw.contrast == 0.3)
            #expect(raw.exposure == 0)
            #expect(try await library.recipe("DSC1 (Otos).heic") == Self.cropped())

            let later = EditCrop(left: 0, top: 0, width: 0.8, height: 0.8)
            _ = try await library.store.setEditRecipe(Self.cropped(later), for: library.id("DSC1 (Otos).heic"))
            #expect(try await library.crops() == ["DSC1.ARW": later, "DSC1.HIF": later, "DSC1 (Otos).heic": later])
            #expect(try await library.recipe("DSC1.HIF")?.exposure == 0.7)

            _ = try await library.store.setEditRecipe(.neutral, for: library.id("DSC1 (Otos).heic"))
            #expect(try await library.crops().isEmpty)
            #expect(try await library.recipe("DSC1.ARW") == light)
        }
    }

    // Validates: ARC-075
    /// A file given the crop owes a new rendering, and is still Otos's to give Auto: its own edit
    /// was never made. The save names every file it framed.
    @Test func aFileGivenTheCropIsDrawnAgainAndStillTakesAuto() async throws {
        try await withLibrary(["DSC1.ARW", "DSC1.JPG"]) { library in
            try await library.size(["DSC1.ARW", "DSC1.JPG"])
            try await library.sql { db in
                try db.execute(sql: "UPDATE media_asset SET rendered_source_size = 1, rendered_source_mtime = 1")
            }
            _ = try await library.store.setEditRecipe(Self.cropped(), for: library.id("DSC1.JPG"))
            let edit = try await library.store.windowReads.renderingEdit(for: library.id("DSC1.ARW"))
            #expect(edit.saved == nil)
            #expect(edit.recipe == Self.cropped())
            #expect(edit.appliesAuto(to: library.id("DSC1.ARW").fileURL))
            try await library.sql { db in
                let drawnFrom = try Int64.fetchOne(db, sql: "SELECT rendered_source_size FROM media_asset WHERE relative_path = 'DSC1.ARW'")
                #expect(drawnFrom == nil)
            }
            let details = try await library.store.windowReads.mediaTileDetails(for: [library.id("DSC1.ARW")])
            let tile = try #require(details[library.id("DSC1.ARW")])
            #expect(tile.editRecipe?.crop == Self.crop)
            #expect(tile.editIsDefaultAuto)
        }
    }

    // Validates: ARC-075
    /// A crop is fractions of a frame: a file of another shape is framed apart, and so is one
    /// whose size is not known yet, until it is read.
    @Test func onlyFilesThatShowTheSameFrameShareIt() async throws {
        try await withLibrary(["DSC1.ARW", "DSC1.HIF", "DSC1 (Otos).heic"]) { library in
            await library.store.setRawPairing(.paired)
            try await library.size(["DSC1.ARW"])
            try await library.size(["DSC1 (Otos).heic"], CGSize(width: 6000, height: 3376))
            _ = try await library.store.setEditRecipe(Self.cropped(), for: library.id("DSC1.ARW"))
            #expect(try await library.crops() == ["DSC1.ARW": Self.crop])

            await library.store.photosSettled()
            // A few pixels fewer than the RAW, as cameras write them.
            try await library.size(["DSC1.HIF"], CGSize(width: 5984, height: 3984))
            await library.store.photosSettled()
            #expect(try await library.crops() == ["DSC1.ARW": Self.crop, "DSC1.HIF": Self.crop])
        }
    }

    // Validates: ARC-075
    /// A burst's frames are photos of their own; identical copies are one.
    @Test func burstFramesAreFramedApartAndCopiesTogether() async throws {
        try await withLibrary(["IMG_1.HEIC", "IMG_2.HEIC", "a/COPY.HEIC", "b/COPY.HEIC"], sameBytes: ["a/COPY.HEIC", "b/COPY.HEIC"]) { library in
            try await library.size(["IMG_1.HEIC", "IMG_2.HEIC"], burst: "B1")
            try await library.size(["a/COPY.HEIC", "b/COPY.HEIC"])
            try await library.digest(["a/COPY.HEIC", "b/COPY.HEIC"])
            _ = try await library.store.setEditRecipe(Self.cropped(), for: library.id("IMG_1.HEIC"))
            _ = try await library.store.setEditRecipe(Self.cropped(), for: library.id("a/COPY.HEIC"))
            #expect(try await Set(library.crops().keys) == ["IMG_1.HEIC", "a/COPY.HEIC", "b/COPY.HEIC"])
        }
    }

    // Validates: ARC-075
    /// Shown separately a RAW and its JPEG are framed apart; shown as one again, the latest
    /// framing is both's.
    @Test func filesShownAsOneAgainTakeTheLatestFraming() async throws {
        try await withLibrary(["DSC1.ARW", "DSC1.JPG"]) { library in
            try await library.size(["DSC1.ARW", "DSC1.JPG"])
            await library.store.setRawPairing(.separate)
            await library.store.photosSettled()
            let latest = EditCrop(left: 0, top: 0, width: 0.9, height: 0.9)
            _ = try await library.store.setEditRecipe(Self.cropped(), for: library.id("DSC1.JPG"))
            _ = try await library.store.setEditRecipe(Self.cropped(latest), for: library.id("DSC1.ARW"))
            #expect(try await library.crops() == ["DSC1.ARW": latest, "DSC1.JPG": Self.crop])

            await library.store.setRawPairing(.paired)
            await library.store.photosSettled()
            #expect(try await library.crops() == ["DSC1.ARW": latest, "DSC1.JPG": latest])
        }
    }

    // Validates: ARC-075, APP-077
    /// A crop of a converted RAW's photo is no edit of the RAW: the conversion is not behind it.
    @Test func aCropNeverMakesAConversionOutOfDate() async throws {
        try await withLibrary(["DSC1.ARW", "DSC1.HIF"]) { library in
            try await library.size(["DSC1.ARW", "DSC1.HIF"])
            try await library.sql { db in
                let neutral = try CatalogStore.editRecipeJSON(.neutral)
                try db.execute(sql: "UPDATE media_asset SET converted_recipe_json = ? WHERE relative_path = 'DSC1.ARW'", arguments: [neutral])
                try db.execute(sql: "UPDATE media_asset SET is_raw_conversion = 1 WHERE relative_path = 'DSC1.HIF'")
            }
            _ = try await library.store.setEditRecipe(Self.cropped(), for: library.id("DSC1.ARW"))
            #expect(try await library.crops() == ["DSC1.ARW": Self.crop, "DSC1.HIF": Self.crop])
            try await library.sql { db in
                let isEdited = try Bool.fetchOne(db, sql: "SELECT \(EditSQL.isOwnAuthored()) FROM media_asset WHERE relative_path = 'DSC1.ARW'")
                #expect(isEdited == false)
            }
        }
    }

    // Validates: ARC-075
    /// A conversion developed already cropped shows another frame: it is never cropped twice.
    @Test func aConversionDevelopedCroppedIsNotCroppedAgain() async throws {
        try await withLibrary(["DSC1.ARW", "DSC1.HIF"]) { library in
            try await library.size(["DSC1.ARW", "DSC1.HIF"])
            try await library.sql { db in
                let developed = try CatalogStore.editRecipeJSON(Self.cropped())
                try db.execute(sql: "UPDATE media_asset SET converted_recipe_json = ? WHERE relative_path = 'DSC1.ARW'", arguments: [developed])
                try db.execute(sql: "UPDATE media_asset SET is_raw_conversion = 1 WHERE relative_path = 'DSC1.HIF'")
            }
            _ = try await library.store.setEditRecipe(Self.cropped(), for: library.id("DSC1.ARW"))
            #expect(try await library.crops() == ["DSC1.ARW": Self.crop])
        }
    }

    // Validates: ARC-075
    /// Moving a duplicate to the Trash carries its framing to the photo kept, every file of it, and
    /// undoing the move takes it off again.
    @Test func aDuplicatesFramingIsCarriedToThePhotoKept() async throws {
        try await withLibrary(["a.JPG", "DSC1.ARW", "DSC1.JPG"]) { library in
            try await library.size(["a.JPG", "DSC1.ARW", "DSC1.JPG"])
            _ = try await library.store.setEditRecipe(Self.cropped(exposure: 0.7), for: library.id("a.JPG"))
            let batch = MediaTrashBatchID()
            _ = try await library.store.markPendingTrash([library.id("a.JPG")], batch: batch, carrying: [
                DuplicateCarry(from: library.id("a.JPG"), to: library.id("DSC1.JPG"), work: .edit),
            ])
            #expect(try await library.crops() == ["DSC1.ARW": Self.crop, "DSC1.JPG": Self.crop])
            #expect(try await library.recipe("DSC1.JPG")?.exposure == 0.7)
            #expect(try await library.recipe("DSC1.ARW")?.exposure == 0)

            _ = try await library.store.clearPendingTrash([library.id("a.JPG")])
            _ = try await library.store.revertCarriedWork(batch: batch, restored: [library.id("a.JPG")])
            #expect(try await library.crops() == ["a.JPG": Self.crop])
            #expect(try await library.recipe("DSC1.JPG") == nil)
        }
    }

    // Validates: ARC-075
    /// v103 takes the framing out of each recipe and orders the photos framed before by when
    /// their previews were written; an unframed recipe keeps its text and names no act.
    @Test func theMigrationOrdersOldCropsByWhenTheirPreviewsWereWritten() async throws {
        let previews = try makeTestDirectory()
        for (name, written) in [("older.jpg", 1000.0), ("newer.jpg", 2000), ("newest.jpg", 3000)] {
            let url = previews.appending(path: name)
            try Data(name.utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: written)], ofItemAtPath: url.path(percentEncoded: false)
            )
        }
        let queue = try DatabaseQueue()
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.rawIPhoneLookMigrationIdentifier)
        var light = EditRecipe.neutral
        light.exposure = 0.7
        let lightJSON = try CatalogStore.editRecipeJSON(light)
        let croppedJSON = try CatalogStore.editRecipeJSON(Self.cropped(exposure: 0.7))
        try await queue.write { db in
            try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
            // The newer preview belongs to the row written first and edited less.
            // A RAW's was drawn again for its HDR, so its date is that of no edit.
            for (path, recipe, preview, revision, owed) in [
                ("a.HIF", croppedJSON, "newer.jpg", 1, 0), ("a.ARW", croppedJSON, "older.jpg", 9, 1),
                ("b.JPG", lightJSON, "older.jpg", 1, 0), ("c.JPG", croppedJSON, "gone.jpg", 1, 0),
                ("d.ARW", croppedJSON, "newest.jpg", 2, 0),
            ] {
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, name_sort_key,
                    edit_recipe_json, preview_path, edit_revision, preview_hdr_owed, kind)
                VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [path, path, path, recipe, preview, revision, owed, path.hasSuffix("ARW") ? "raw" : "image"])
            }
        }
        try CatalogStore.migrator(observing: nil, previews: previews).migrate(queue)
        try await queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT relative_path, edit_recipe_json, framing_json, framing_sequence FROM media_asset")
            var acts: [String: Int64] = [:]
            for row in rows {
                let path: String = row["relative_path"]
                acts[path] = row["framing_sequence"]
                #expect(row["edit_recipe_json"] as String? == lightJSON, "\(path)")
                let recipe = try CatalogStore.editRecipe(row)
                #expect(recipe?.exposure == 0.7, "\(path)")
                #expect(recipe?.framing == (path == "b.JPG" ? .neutral : Self.cropped().framing), "\(path)")
            }
            #expect(acts == ["c.JPG": 1, "d.ARW": 2, "a.ARW": 3, "a.HIF": 4])
        }
    }

    // Validates: ARC-075
    /// A launch gives the photos framed file by file before the latest framing on any of them.
    @Test func aLaunchBringsPhotosFramedFileByFileInLine() async throws {
        try await withLibrary(["DSC1.ARW", "DSC1.HIF", "DSC1 (Otos).heic"]) { library in
            try await library.size(["DSC1.ARW", "DSC1.HIF", "DSC1 (Otos).heic"])
            let latest = EditCrop(left: 0, top: 0, width: 0.9, height: 0.9)
            try await library.sql { db in
                for (path, crop, act) in [("DSC1.ARW", Self.crop, 1), ("DSC1.HIF", latest, 2)] {
                    try db.execute(
                        sql: "UPDATE media_asset SET framing_json = ?, framing_sequence = ? WHERE relative_path = ?",
                        arguments: [CatalogStore.framingJSON(Self.cropped(crop).framing), act, path]
                    )
                }
            }
            await library.store.shutdown()

            let store = makeTestStore(location: .databaseFile(library.databaseURL))
            let relaunched = Library(store: store, rootPath: library.rootPath, databaseURL: library.databaseURL)
            await store.setRawPairing(.paired)
            try await store.start(scansSavedLibraries: false)
            await store.photosSettled()
            let crops = try await relaunched.crops()
            await store.shutdown()
            #expect(crops == ["DSC1.ARW": latest, "DSC1.HIF": latest, "DSC1 (Otos).heic": latest])
        }
    }

    // Validates: APP-076
    /// The file chosen to show a stack is published at once, not on the cadence, which here never
    /// comes: until it is, the viewer would show the file chosen before.
    @Test func theFileChosenToShowAStackIsPublishedAtOnce() async throws {
        try await withLibrary(["DSC1.ARW", "DSC1.JPG"]) { library in
            let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .seconds(3600))
            let recorder = AsyncValueRecorder<CatalogWindowState>()
            let stream = await projection.states(
                store: library.store, initialRequest: CatalogQueryRequest(descriptor: .default, generation: 0)
            )
            let recordingTask = Task {
                for await state in stream {
                    await recorder.append(state)
                }
            }
            defer { recordingTask.cancel() }
            _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs == [library.id("DSC1.JPG")] }
            _ = try await library.store.setStackKeyChoices([library.id("DSC1.ARW"): 1000], kind: .pair)
            let shown = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs == [library.id("DSC1.ARW")] }
            #expect(shown.last?.mediaGrid.orderedAssetIDs == [library.id("DSC1.ARW")])
        }
    }

    private struct Library {
        let store: CatalogStore
        let rootPath: LibraryRootPath
        let databaseURL: URL

        func id(_ path: String) -> MediaAssetID {
            MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: path))
        }

        func recipe(_ path: String) async throws -> EditRecipe? {
            try await store.windowReads.editRecipe(for: id(path))?.recipe
        }

        /// The crop of every file that has one.
        func crops() async throws -> [String: EditCrop] {
            let ids = try await store.windowReads.orderedAssetIDs(
                for: CatalogQueryDescriptor(scope: .library(rootPath)), availableLibraryPaths: [rootPath]
            ).ids
            var crops: [String: EditCrop] = [:]
            for id in ids {
                crops[id.relativePath.rawValue] = try await recipe(id.relativePath.rawValue)?.crop
            }
            return crops
        }

        /// Reads each file's metadata, as enrichment would: its size, and the burst it is of.
        func size(_ paths: [String], _ size: CGSize = PhotoFramingTests.landscape, burst: String? = nil) async throws {
            let assets = try await store.windowReads.mediaAssets(for: paths.map(id))
            _ = await store.applyEnrichmentBatch(assets.values.map { asset in
                EnrichmentResult(
                    id: asset.id,
                    metadata: AssetMetadata(
                        timestamps: [], pixelWidth: Int(size.width), pixelHeight: Int(size.height), burstIdentifier: burst,
                        isRawConversion: asset.id.relativePath.fileName.contains("(Otos)") ? true : nil
                    ),
                    enrichedKind: asset.id.relativePath.fileExtension.lowercased() == "arw" ? .raw : .image,
                    thumbnailPath: nil,
                    sourceSize: asset.byteSize,
                    sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt),
                    contentHash: nil
                )
            })
        }

        func digest(_ paths: [String]) async throws {
            for asset in try await store.windowReads.mediaAssets(for: paths.map(id)).values {
                _ = try await store.applyContentHash(ContentHashResult(
                    id: asset.id,
                    contentHash: #require(ContentDigest(bytes: Array(Insecure.SHA1.hash(data: Data(contentsOf: asset.id.fileURL))))),
                    sourceSize: asset.byteSize,
                    sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt)
                ))
            }
        }

        func sql(_ body: @escaping @Sendable (Database) throws -> Void) async throws {
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try await queue.write(body)
            try queue.close()
        }
    }

    private func withLibrary(
        _ files: [String], sameBytes: Set<String> = [], _ body: (Library) async throws -> Void
    ) async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Photos", directoryHint: .isDirectory)
        for file in files {
            let url = root.appending(path: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((sameBytes.contains(file) ? "copies" : file).utf8).write(to: url)
        }
        let databaseURL = temp.appending(path: "Catalog/catalog.sqlite")
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = makeTestStore(location: .databaseFile(databaseURL), scanCadence: .milliseconds(5))
        do {
            try await store.addLibrary(url: root)
            let scanned = try await waitForCatalogStoreState(store) { !$0.isScanning }
            try #require(scanned.testAssets.count == files.count)
            let rootPath = try CatalogPath.normalizedExistingDirectoryPath(for: root)
            try await body(Library(store: store, rootPath: rootPath, databaseURL: databaseURL))
        } catch {
            await store.shutdown()
            throw error
        }
        await store.shutdown()
    }
}
