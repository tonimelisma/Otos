import CoreImage
import Foundation
import GRDB
@testable import OtosKit
import Testing

/// A RAW's default look (ADR 0073): Apple's Auto under the sliders everywhere the photo is
/// drawn, Settings ▸ General's switch for every RAW, and the Edit pane's for one photo. RAWs are
/// linear DNGs the test writes (`RAWFixtures`).
@Suite(.testScope)
struct DefaultLookTests {
    private let context = CIContext(options: [.cacheIntermediates: false])

    // Validates: APP-108
    /// An unedited RAW is drawn with Apple's Auto read from the photo as shot, before anyone
    /// presses Auto and with every slider at zero: Apple brightens the dark scene, so the drawn
    /// photo is brighter than its plain development.
    @Test func anUneditedRAWIsDrawnWithApplesAuto() async throws {
        let url = try Self.darkRAW()
        let look = try await Self.offPool { try ImageRenderer.defaultLookReading(ImageRenderer.StillSource.read(url)) }
        #expect(look.toneCurve != nil, "Apple's Auto sets a tone curve for the dark scene: \(look.logValue)")

        let plain = try await ImageRenderer.interactive.render(url, longEdge: 2560, defaultLook: false).image
        let looked = try await ImageRenderer.interactive.render(url, longEdge: 2560, defaultLook: true).image

        #expect(meanLuminance(looked) > meanLuminance(plain) + 0.03, "\(meanLuminance(plain)) → \(meanLuminance(looked))")
    }

    // Validates: APP-108
    /// The look is read from the photo as shot, whatever is drawn: an export at full size, a
    /// photo whose exposure moved (each from a development of its own) and a thumbnail (from its
    /// own development) read the same filters, so they show one look.
    @Test func everyRenderReadsTheSameLook() async throws {
        let source = try ImageRenderer.StillSource.read(Self.darkRAW())
        let (shared, separate) = try await Self.offPool {
            let opened = try ImageRenderer.openRAW(source, outputLongEdge: ThumbnailStore.previewMaxPixelSize, recipe: .neutral)
            return try (
                ImageRenderer.defaultLookReading(
                    source, asShot: ImageRenderer.heldInMemory(ImageRenderer.developedRAW(opened.filter, recipe: .neutral))
                ),
                ImageRenderer.defaultLookReading(source)
            )
        }

        #expect(shared == separate)
    }

    // Validates: APP-108
    /// The deterministic twin of the look's cost: a thumbnail of a RAW whose pipeline is as shot —
    /// enrichment's render of nearly every RAW — reads its look from its own development and
    /// develops the RAW once; an export at full size, a crop or a moved exposure develops it
    /// once more for the reading.
    @Test func aThumbnailReadsItsLookFromItsOwnDevelopment() {
        let native = CGSize(width: 6000, height: 4000)
        func scale(_ recipe: EditRecipe, _ longEdge: Int?) -> Float {
            ImageRenderer.rawScaleFactor(nativeSize: native, outputLongEdge: longEdge, recipe: recipe)
        }
        let sliders = EditRecipe(contrast: 20, vibrance: 10, defaultLook: true)
        let exposed = EditRecipe(exposure: 0.5, defaultLook: true)
        let cropped = EditRecipe(crop: EditCrop(left: 0, top: 0, width: 0.5, height: 0.5), defaultLook: true)

        #expect(ImageRenderer.readsLookFromOwnDevelopment(sliders, scaleFactor: scale(sliders, 2560), nativeSize: native))
        #expect(!ImageRenderer.readsLookFromOwnDevelopment(sliders, scaleFactor: scale(sliders, nil), nativeSize: native))
        #expect(!ImageRenderer.readsLookFromOwnDevelopment(exposed, scaleFactor: scale(exposed, 2560), nativeSize: native))
        #expect(!ImageRenderer.readsLookFromOwnDevelopment(cropped, scaleFactor: scale(cropped, 2560), nativeSize: native))
    }

    // Validates: APP-110
    /// A photo's own choice decides over Settings, both ways.
    @Test func aPhotosOwnChoiceDecidesOverSettings() async throws {
        let url = try Self.darkRAW()
        let plain = try await ImageRenderer.interactive.render(url, longEdge: 2560, defaultLook: false).image
        let looked = try await ImageRenderer.interactive.render(url, longEdge: 2560, defaultLook: true).image

        let turnedOff = try await ImageRenderer.interactive.render(
            url, longEdge: 2560, recipe: EditRecipe(defaultLook: false), defaultLook: true
        ).image
        let turnedOn = try await ImageRenderer.interactive.render(
            url, longEdge: 2560, recipe: EditRecipe(defaultLook: true), defaultLook: false
        ).image

        #expect(Self.pixels(turnedOff) == Self.pixels(plain))
        #expect(Self.pixels(turnedOn) == Self.pixels(looked))
    }

    // Validates: APP-108
    /// A photo that is not a RAW has no default look: Settings changes nothing of it, and its
    /// render is keyed exactly as before.
    @Test func aPhotoThatIsNotARAWHasNoLook() async throws {
        let url = try makeTestDirectory().appending(path: "gradient.jpg")
        try writeGradientJPEG(to: url)
        let on = try await ImageRenderer.interactive.render(url, longEdge: nil, defaultLook: true).image
        let off = try await ImageRenderer.interactive.render(url, longEdge: nil, defaultLook: false).image

        #expect(Self.pixels(on) == Self.pixels(off))
        #expect(DefaultLook.resolved(EditRecipe(exposure: 1), setting: true, hasLook: false) == EditRecipe(exposure: 1))
    }

    // Validates: APP-105, APP-108
    /// Auto on top of the look: the look already holds Apple's Auto, so the sliders Auto sets
    /// stay near zero and the picture stays where the look put it.
    @Test func autoOnTopOfTheLookKeepsTheSlidersNearZero() async throws {
        let context = context
        let result = try await Self.offPool {
            let fit = AutoAdjustmentFit(context: context)
            let scene = fit.cached(AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops))
            let apple = AppleAuto(reading: scene)
            return AutoAdjustmentFit(context: context, look: apple).fitStill(scene, apple: apple)
        }

        #expect(result.deltaE < 0.5, "ΔE \(result.deltaE)")
        #expect(abs(result.recipe.exposure) < 0.15, "exposure \(result.recipe.exposure)")
        #expect(abs(result.recipe.shadows) < 10 && abs(result.recipe.vibrance) < 10, "\(result.recipe)")
    }

    // Validates: APP-109
    /// Turning Settings' default look off releases every RAW rendering drawn under it, so
    /// enrichment draws each again; a RAW with its own choice, a photo that is not a RAW and a
    /// RAW never rendered are left as they are. Setting the value it holds changes nothing.
    @Test func turningTheSettingOffReleasesTheRenderingsDrawnUnderIt() async throws {
        let databaseURL = try makeTestDirectory().appending(path: "db/catalog.sqlite")
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fresh = makeTestStore(location: .databaseFile(databaseURL))
        try await fresh.start(scansSavedLibraries: false)
        await fresh.shutdown()
        let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
        try await queue.write { db in
            try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
            for row in [
                SeedRow(name: "follows.arw", kind: "raw", recipe: nil, rendered: true),
                SeedRow(name: "own.arw", kind: "raw", recipe: #"{"defaultLook":true}"#, rendered: true),
                SeedRow(name: "still.jpg", kind: "image", recipe: nil, rendered: true),
                SeedRow(name: "unrendered.arw", kind: "raw", recipe: nil, rendered: false),
            ] {
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, name_sort_key, kind,
                    edit_recipe_json, rendered_source_size, rendered_source_mtime)
                VALUES (1, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    row.name, row.name, row.name, row.kind, row.recipe, row.rendered ? 10 : nil, row.rendered ? 1 : nil,
                ])
            }
        }
        let store = makeTestStore(location: .databaseFile(databaseURL))
        try await store.start(scansSavedLibraries: false)
        #expect(try await store.windowReads.defaultLook())

        try await store.setDefaultLook(false)
        #expect(try await store.windowReads.defaultLook() == false)
        #expect(try await Self.rendered(queue) == [
            "follows.arw": false, "own.arw": true, "still.jpg": true, "unrendered.arw": false,
        ])
        try await queue.write { db in
            try db.execute(sql: "UPDATE media_asset SET rendered_source_size = 10 WHERE relative_path = 'follows.arw'")
        }
        try await store.setDefaultLook(false)
        await store.shutdown()

        #expect(try await Self.rendered(queue) == [
            "follows.arw": true, "own.arw": true, "still.jpg": true, "unrendered.arw": false,
        ])
    }

    /// Which rows hold a rendering, by path.
    private static func rendered(_ queue: DatabaseQueue) async throws -> [String: Bool] {
        try await queue.read { db in
            try Dictionary(uniqueKeysWithValues: Row.fetchAll(
                db, sql: "SELECT relative_path, rendered_source_size FROM media_asset"
            ).map { ($0["relative_path"] as String, ($0["rendered_source_size"] as Int64?) != nil) })
        }
    }

    // Validates: APP-109
    /// A rendering drawn under the setting before it changed is refused when it lands, from
    /// enrichment and from the Edit pane alike; one drawn under the new setting applies.
    @Test func aRenderingDrawnUnderTheOldSettingIsRefused() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "dng", write: RAWFixtures.writeDarkScene) { library in
            let id = library.ids[0]
            let saved = try await library.store.setEditRecipe(EditRecipe(exposure: 0.5), for: id)
            let revision = try #require(saved.saved?.revision)
            try await library.store.setDefaultLook(false)
            func enriched(under defaultLook: Bool) -> EnrichmentResult {
                EnrichmentResult(
                    id: id,
                    metadata: nil,
                    rendering: EnrichedRendering(thumbnailPath: nil),
                    sourceSize: saved.sourceSize,
                    sourceMTimeSeconds: saved.sourceMTimeSeconds,
                    contentHash: nil,
                    editRevision: revision,
                    defaultLook: defaultLook
                )
            }

            #expect(await library.store.applyEnrichmentBatch([enriched(under: true)]) == .applied(count: 0))
            #expect(await library.store.applyEnrichmentBatch([enriched(under: false)]) == .applied(count: 1))

            let stale = try stagedProducts(
                for: id, revision: revision, result: saved, in: library.thumbnailDirectory, defaultLook: true
            )
            #expect(await library.store.applyRenderedEditProducts(stale) == false)
            let current = try stagedProducts(
                for: id, revision: revision, result: saved, in: library.thumbnailDirectory, defaultLook: false
            )
            #expect(await library.store.applyRenderedEditProducts(current))
        }
    }

    // Validates: APP-110
    /// The Edit pane's Default Look checkbox: a RAW shows it on while Settings is on; turning it
    /// off saves the photo's own choice as one step, `Default Look`; turning it back on follows
    /// Settings again, which leaves no edit.
    @MainActor
    @Test func theCheckboxSavesThePhotosChoiceAsOneStep() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "dng", write: RAWFixtures.writeDarkScene) { library in
            let id = library.ids[0]
            let model = library.makeEditModel()
            model.toggleInspector(.edit)
            model.selectAll()
            try await waitUntil { model.editSession.editTarget?.id == id && model.editSession.canEdit }
            try await waitUntil { model.editSession.editPhotoFacts?.isRAW == true }
            #expect(model.editSession.showsDefaultLook)

            model.editSession.setDefaultLook(false)
            #expect(!model.editSession.showsDefaultLook)
            try await waitUntil { model.editSession.hasSettledEdits }
            #expect(try await library.store.windowReads.editRecipe(for: id)?.recipe == EditRecipe(defaultLook: false))
            #expect(model.undoMenuState.undoTitle == "Undo Default Look")

            model.editSession.setDefaultLook(true)
            try await waitUntil { model.editSession.hasSettledEdits }
            #expect(try await library.store.windowReads.editRecipe(for: id)?.recipe == .neutral)
        }
    }

    // Validates: APP-110
    /// The choice is part of the recipe: saved only when made, kept by Auto, and an edit of the
    /// pixels.
    @Test func theChoiceIsPartOfTheRecipe() throws {
        let chosen = EditRecipe(exposure: 1, defaultLook: false)
        let json = try CatalogStore.editRecipeJSON(chosen)
        #expect(json.contains(#""defaultLook":false"#))
        #expect(try CatalogStore.editRecipe(json: json) == chosen)
        #expect(try !CatalogStore.editRecipeJSON(.neutral).contains("defaultLook"))
        #expect(chosen.autoBase == EditRecipe(defaultLook: false))
        #expect(EditRecipe(defaultLook: false).editsPixels)
    }

    /// A catalog row the release test writes before the store opens.
    private struct SeedRow {
        let name: String
        let kind: String
        let recipe: String?
        let rendered: Bool
    }

    /// `work` on a queue of its own, as the app runs it on a render lane's: opening a RAW blocks
    /// its thread until Apple's support for its camera is reported present
    /// (`ImageRenderer.fetchResources`), and Apple's Auto blocks on Vision's face detection. Three
    /// such tests on the cooperative pool's three threads on a runner starved both and the run.
    static func offPool<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withTaskExecutorPreference(DispatchSerialQueue(label: "net.melisma.Otos.tests.defaultLook")) {
            try work()
        }
    }

    /// A dark RAW in a fresh folder.
    static func darkRAW() throws -> URL {
        let url = try makeTestDirectory().appending(path: "dark.dng")
        try RAWFixtures.writeDarkScene(to: url)
        return url
    }

    /// Every byte of an image drawn into 8-bit sRGB.
    static func pixels(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }
}
