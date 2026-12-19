import CoreImage
import Foundation
import GRDB
@testable import OtosKit
import Synchronization
import Testing

/// One Auto, Lightroom's kind (ADR 0075, ADR 0076): while Settings applies Auto by default,
/// enrichment writes Auto's slider values into every unedited RAW's and camera HDR video's recipe
/// and draws the item with them;
/// Revert to Original keeps a photo from getting it again; turning the setting off takes back
/// only what Auto applied that nobody changed since. RAWs are linear DNGs the test writes
/// (`RAWFixtures`).
@Suite(.testScope)
struct DefaultAutoTests {
    // Validates: APP-108
    /// An unedited RAW enriched while Apply Auto is on gets exactly the values the Edit pane's
    /// Auto reads for it, as its recipe, in the write that applies the rendering drawn with them;
    /// it is then a photo with a recipe, which Otos does not count as the person's edit.
    @Test func anUneditedRAWGetsTheEditPanesAutoAsItsRecipe() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "dng", write: RAWFixtures.writeDarkScene) { library in
            let id = library.ids[0]
            let pane = LiveEditRenderer()
            _ = try await pane.open(id.fileURL)
            let reading = try #require(try await pane.autoAdjustment(id.fileURL, recipe: .neutral))
            let expected = reading.recipe
            #expect(expected.exposure > 0, "Auto brightens the dark scene: \(expected)")
            // The deterministic twin of Auto's cost per RAW (ADR 0075): one reading, of at most 20
            // small developments (ADR 0068 measured a median 14 on reference RAWs).
            #expect(reading.result.developments <= 20, "\(reading.result.developments) developments")

            let edit = try await library.store.backgroundReads.renderingEdit(for: id)
            #expect(edit.appliesAuto(to: id.fileURL))
            let result = try await Self.enrich(id, edit: edit, in: library)
            #expect(result.defaultAuto == DefaultAutoSetting())
            #expect(result.defaultAutoRecipe == expected)

            #expect(await library.store.applyEnrichmentBatch([result]) == .applied(count: 1))
            let stored = try await library.store.windowReads.editRecipe(for: id)
            #expect(stored == StoredEditRecipe(recipe: expected, revision: 1))
            let detail = try #require(try await library.store.windowReads.mediaTileDetails(for: [id])[id])
            #expect(detail.editRecipe == expected && detail.renderedRevision == 1 && detail.editIsDefaultAuto)
            #expect(!MediaAssetTilePresentation.isEdited(detail))
            #expect(try await library.store.windowReads.photoInfoOverlay(for: id)?.isEdited == false)
        }
    }

    // Validates: APP-108, APP-109
    /// Auto is read only for a RAW with no recipe while the setting is on: never with the setting
    /// off, for a RAW with a recipe (a reverted one's included) or for a still that is not a RAW.
    @Test func autoIsReadOnlyForAnUneditedRAWWhileTheSettingIsOn() async throws {
        let directory = try makeTestDirectory()
        let raw = directory.appending(path: "dark.dng")
        try RAWFixtures.writeDarkScene(to: raw)
        let still = directory.appending(path: "gradient.jpg")
        try writeGradientJPEG(to: still)
        let reads = Mutex(0)
        let enricher = try MediaEnricher.live(
            thumbnailDirectory: makeTestDirectory(),
            readinessChecker: TestEnrichmentReadinessChecker(result: .materialized),
            readDefaultAuto: { _ in
                reads.withLock { $0 += 1 }
                throw ImageRenderer.RenderError.unreadable
            }
        )
        func enriched(_ url: URL, _ edit: RenderingEdit) async throws -> EnrichmentResult {
            let id = MediaAssetID(libraryRootPath: LibraryRootPath(rawValue: directory.path(percentEncoded: false)),
                                  relativePath: MediaRelativePath(rawValue: url.lastPathComponent))
            guard case let .complete(result) = await enricher.enrich(id, .localFile(url), 100, 1000, [.rendering], edit) else {
                throw ImageRenderer.RenderError.renderFailed
            }
            return result
        }

        let off = try await enriched(raw, RenderingEdit(saved: nil, revision: 0, defaultAuto: DefaultAutoSetting.off))
        #expect(off.defaultAuto == DefaultAutoSetting.off && off.defaultAutoRecipe == nil)
        let reverted = try await enriched(raw, RenderingEdit(saved: .neutral, revision: 2, defaultAuto: DefaultAutoSetting()))
        #expect(reverted.defaultAuto == nil && reverted.defaultAutoRecipe == nil && reverted.editRevision == 2)
        let jpeg = try await enriched(still, RenderingEdit(saved: nil, revision: 0, defaultAuto: DefaultAutoSetting()))
        #expect(jpeg.defaultAuto == nil && jpeg.defaultAutoRecipe == nil)
        #expect(reads.withLock { $0 } == 0)

        // A reading that fails leaves the photo drawn as shot, with no recipe for the catalog.
        let failed = try await enriched(raw, RenderingEdit(saved: nil, revision: 0, defaultAuto: DefaultAutoSetting()))
        #expect(reads.withLock { $0 } == 1)
        #expect(failed.defaultAuto == DefaultAutoSetting() && failed.defaultAutoRecipe == nil && failed.rendering != nil)
    }

    // Validates: APP-109
    /// A rendering decided under the setting before it changed is refused when it lands, and so
    /// is Auto landing on a photo someone edited meanwhile; one decided under the current setting
    /// applies.
    @Test func aRenderingDecidedUnderTheOldSettingIsRefused() async throws {
        try await withEditableLibrary(fileCount: 2, fileExtension: "dng", write: RAWFixtures.writeDarkScene) { library in
            let (auto, plain) = (library.ids[0], library.ids[1])
            let values = EditRecipe(exposure: 0.8, shadows: 30)
            try await library.store.setDefaultAuto(DefaultAutoSetting.off)
            #expect(try await library.store.applyEnrichmentBatch([Self.result(auto, recipe: values, library)]) == .applied(count: 0))
            #expect(try await library.store.applyEnrichmentBatch([Self.result(plain, decidedUnder: DefaultAutoSetting(), library)]) == .applied(count: 0))
            #expect(try await library.store.applyEnrichmentBatch([
                Self.result(plain, decidedUnder: DefaultAutoSetting.off, library),
            ]) == .applied(count: 1))

            try await library.store.setDefaultAuto(DefaultAutoSetting())
            _ = try await library.store.setEditRecipe(EditRecipe(contrast: 10), for: auto)
            #expect(try await library.store.applyEnrichmentBatch([Self.result(auto, recipe: values, library)]) == .applied(count: 0))
            #expect(try await library.store.windowReads.editRecipe(for: auto)?.recipe == EditRecipe(contrast: 10))
        }
    }

    // Validates: APP-108, APP-109
    /// Turning the setting off takes Auto back from every photo it applied to that nobody changed
    /// since — no recipe, its next revision, drawn again — and leaves a photo someone edited after
    /// Auto, or reverted to its original, as it is. Turning it on releases the unedited RAWs Otos
    /// rendered, so Auto is applied to them, and never one reverted. The value it already holds
    /// changes nothing.
    @Test func turningTheSettingOffTakesBackOnlyTheAutoNobodyChanged() async throws {
        try await withEditableLibrary(fileCount: 3, fileExtension: "dng", write: RAWFixtures.writeDarkScene) { library in
            let (kept, edited, reverted) = (library.ids[0], library.ids[1], library.ids[2])
            let values = EditRecipe(exposure: 0.8, shadows: 30)
            for id in library.ids {
                #expect(try await library.store.applyEnrichmentBatch([Self.result(id, recipe: values, library)]) == .applied(count: 1))
            }
            _ = try await library.store.setEditRecipe(EditRecipe(exposure: 1.1, shadows: 30), for: edited)
            _ = try await library.store.setEditRecipe(.neutral, for: reverted)
            let editedDetail = try #require(try await library.store.windowReads.mediaTileDetails(for: [edited])[edited])
            #expect(MediaAssetTilePresentation.isEdited(editedDetail))

            try await library.store.setDefaultAuto(DefaultAutoSetting.off)
            try await library.store.setDefaultAuto(DefaultAutoSetting.off)
            #expect(try await library.store.windowReads.defaultAuto() == DefaultAutoSetting.off)
            let takenBack = try await library.store.backgroundReads.renderingEdit(for: kept)
            #expect(takenBack.saved == nil && takenBack.revision == 2 && !takenBack.appliesAuto(to: kept.fileURL))
            #expect(try await library.store.windowReads.editRecipe(for: edited)?.recipe == EditRecipe(exposure: 1.1, shadows: 30))
            #expect(try await library.store.windowReads.editRecipe(for: reverted)?.recipe == .neutral)
            #expect(try await Self.rendered(library) == [kept: false, edited: true, reverted: true])

            // The photo taken back is drawn again as shot, at its new revision.
            #expect(try await library.store.applyEnrichmentBatch([
                Self.result(kept, decidedUnder: DefaultAutoSetting.off, revision: takenBack.revision, library),
            ]) == .applied(count: 1))
            try await library.store.setDefaultAuto(DefaultAutoSetting())
            #expect(try await Self.rendered(library) == [kept: false, edited: true, reverted: true])
            #expect(try await library.store.backgroundReads.renderingEdit(for: kept).appliesAuto(to: kept.fileURL))
            #expect(try await !library.store.backgroundReads.renderingEdit(for: reverted).appliesAuto(to: reverted.fileURL))
        }
    }

    // Validates: APP-108, APP-109
    /// The Edit pane showing an unedited RAW takes Auto's values when they land, and gives them
    /// up when the setting takes them back, so it shows and edits what the grid draws; Revert
    /// to Original then sets the sliders back to zero as one step, and the photo keeps that
    /// recipe, so Auto is not applied to it again.
    @MainActor
    @Test func thePaneFollowsAutoByDefaultAndRevertKeepsItOff() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "dng", write: RAWFixtures.writeDarkScene) { library in
            let id = library.ids[0]
            let model = library.makeEditModel()
            model.toggleInspector(.edit)
            model.selectAll()
            try await waitUntil { model.editSession.editTarget?.id == id && model.editSession.canEdit }
            try await waitUntil { model.editSession.editPhotoFacts?.isRAW == true }
            #expect(model.editSession.editDraft == .neutral)
            var generation: UInt64 = 0
            @MainActor func catalogChanged() {
                generation += 1
                model.applyState(CatalogWindowState(
                    title: "Edit", libraries: [], removableSources: [],
                    mediaGrid: CatalogMediaGridState(
                        scope: .allMedia, orderedAssetIDs: library.ids, detailRefreshGeneration: generation
                    ),
                    filterOptions: .empty, resolvedSidebarSelection: .allMedia, mediaEmptyState: .noMedia,
                    deviceConnectionBanner: nil
                ))
            }

            let values = EditRecipe(exposure: 0.8, shadows: 30)
            #expect(try await library.store.applyEnrichmentBatch([Self.result(id, recipe: values, library)]) == .applied(count: 1))
            catalogChanged()
            try await waitUntil { model.editSession.editDraft == values }

            try await library.store.setDefaultAuto(DefaultAutoSetting.off)
            catalogChanged()
            try await waitUntil { model.editSession.editDraft == .neutral }

            try await library.store.setDefaultAuto(DefaultAutoSetting())
            let again = try await library.store.backgroundReads.renderingEdit(for: id)
            #expect(try await library.store.applyEnrichmentBatch([
                Self.result(id, decidedUnder: DefaultAutoSetting(), revision: again.revision, autoRecipe: values, library),
            ]) == .applied(count: 1))
            catalogChanged()
            try await waitUntil { model.editSession.editDraft == values }
            #expect(model.editSession.canRevertToOriginal)

            model.editSession.revertToOriginal()
            try await waitUntil { model.editSession.hasSettledEdits }
            #expect(try await library.store.windowReads.editRecipe(for: id)?.recipe == .neutral)
            #expect(model.undoMenuState.undoTitle == "Undo Revert to Original")
            #expect(try await !library.store.backgroundReads.renderingEdit(for: id).appliesAuto(to: id.fileURL))
        }
    }

    // Validates: APP-116
    /// With Vivid as the Auto of RAWs, an unedited RAW is drawn with Vivid's values, its recipe in
    /// the same write, and never read; a video still gets its own Auto.
    @Test func anUneditedRAWGetsVividWhenSettingsSaySo() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "dng", write: RAWFixtures.writeDarkScene) { library in
            let id = library.ids[0]
            let vivid = DefaultAutoSetting(raw: .vivid)
            try await library.store.setDefaultAuto(vivid)
            let edit = try await library.store.backgroundReads.renderingEdit(for: id)
            let enricher = MediaEnricher.live(
                thumbnailDirectory: library.thumbnailDirectory,
                readinessChecker: TestEnrichmentReadinessChecker(result: .materialized),
                readDefaultAuto: { _ in
                    Issue.record("Vivid reads no photo")
                    return nil
                }
            )
            let facts = try Self.sourceFacts(id)
            guard case let .complete(result) = await enricher.enrich(
                id, .localFile(id.fileURL), facts.size, facts.mtime, [.rendering], edit
            ) else {
                Issue.record("not complete")
                return
            }
            #expect(result.defaultAuto == vivid && result.defaultAutoRecipe == EditRecipe.neutral.vivid)
            #expect(await library.store.applyEnrichmentBatch([result]) == .applied(count: 1))
            let detail = try #require(try await library.store.windowReads.mediaTileDetails(for: [id])[id])
            #expect(detail.editRecipe == EditRecipe.neutral.vivid && detail.renderedRevision == 1 && detail.editIsDefaultAuto)
            #expect(!MediaAssetTilePresentation.isEdited(detail))
        }
    }

    // Validates: APP-116
    /// Choosing the other Auto for RAWs takes Auto back from the RAWs nobody changed since, and
    /// releases those drawn with no recipe, so they get the new one; an edited or reverted RAW
    /// keeps its own, and a rendering decided under the old choice is refused. With Apply Auto off
    /// the choice touches no photo.
    @Test func choosingTheOtherAutoSwitchesOnlyTheRAWsNobodyChanged() async throws {
        try await withEditableLibrary(fileCount: 4, fileExtension: "dng", write: RAWFixtures.writeDarkScene) { library in
            let (kept, edited, reverted, unread) = (library.ids[0], library.ids[1], library.ids[2], library.ids[3])
            let values = EditRecipe(exposure: 0.8, auto: .normal)
            for id in [kept, edited, reverted] {
                #expect(try await library.store.applyEnrichmentBatch([Self.result(id, recipe: values, library)]) == .applied(count: 1))
            }
            #expect(try await library.store.applyEnrichmentBatch([
                Self.result(unread, decidedUnder: DefaultAutoSetting(), library),
            ]) == .applied(count: 1))
            _ = try await library.store.setEditRecipe(EditRecipe(exposure: 1.1), for: edited)
            _ = try await library.store.setEditRecipe(.neutral, for: reverted)

            let vivid = DefaultAutoSetting(raw: .vivid)
            try await library.store.setDefaultAuto(vivid)
            #expect(try await library.store.windowReads.defaultAuto() == vivid)
            #expect(try await Self.rendered(library) == [kept: false, edited: true, reverted: true, unread: false])
            let edit = try await library.store.backgroundReads.renderingEdit(for: kept)
            #expect(edit == RenderingEdit(saved: nil, revision: 2, defaultAuto: vivid))
            #expect(try await library.store.windowReads.editRecipe(for: edited)?.recipe == EditRecipe(exposure: 1.1))
            #expect(try await library.store.applyEnrichmentBatch([
                Self.result(kept, decidedUnder: DefaultAutoSetting(), revision: 2, autoRecipe: values, library),
            ]) == .applied(count: 0))
            let drawn = try Self.result(kept, decidedUnder: vivid, revision: 2, autoRecipe: EditRecipe.neutral.vivid, library)
            #expect(await library.store.applyEnrichmentBatch([drawn]) == .applied(count: 1))

            let off = DefaultAutoSetting.off
            try await library.store.setDefaultAuto(off)
            let shot = try Self.result(kept, decidedUnder: off, revision: 4, library)
            #expect(await library.store.applyEnrichmentBatch([shot]) == .applied(count: 1))
            try await library.store.setDefaultAuto(DefaultAutoSetting(raw: nil, videos: true))
            #expect(try await Self.rendered(library)[kept] == true)
        }
    }

    // Validates: APP-109
    /// RAWs and videos each have their own choice (ADR 0090): giving up one takes Auto back from
    /// that kind alone, and neither choice decides whether the other kind gets Auto.
    @Test(arguments: [("dng", DefaultAutoSetting(videos: false), DefaultAutoSetting(raw: nil)),
                      ("mov", DefaultAutoSetting(raw: nil), DefaultAutoSetting(videos: false))])
    func eachKindFollowsItsOwnChoice(fileExtension: String, others: DefaultAutoSetting, own: DefaultAutoSetting) async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: fileExtension, write: { try Data("v".utf8).write(to: $0) }) { library in
            let id = library.ids[0]
            let values = EditRecipe(exposure: 0.8)
            #expect(try await library.store.applyEnrichmentBatch([Self.result(id, recipe: values, library)]) == .applied(count: 1))
            try await library.store.setDefaultAuto(others)
            #expect(try await library.store.windowReads.defaultAuto() == others)
            #expect(try await library.store.windowReads.editRecipe(for: id)?.recipe == values)
            #expect(RenderingEdit(saved: nil, revision: 0, defaultAuto: others).appliesAuto(to: id.fileURL))

            try await library.store.setDefaultAuto(own)
            let edit = try await library.store.backgroundReads.renderingEdit(for: id)
            #expect(edit.saved == nil && !edit.appliesAuto(to: id.fileURL))
            #expect(own.rawButton == .normal)
        }
    }

    // Validates: APP-109
    /// A file named as a RAW whose bytes are a picture's is given a RAW's Auto by its name, so
    /// giving the RAWs' Auto up takes it back too.
    @Test func aPictureNamedAsARAWGivesItsAutoBackWithTheRAWs() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "dng", write: { try Data("v".utf8).write(to: $0) }) { library in
            let id = library.ids[0]
            #expect(try await library.store.applyEnrichmentBatch([
                Self.result(id, recipe: EditRecipe(exposure: 0.8), library),
            ]) == .applied(count: 1))
            try await makeTestDatabaseQueue(path: library.databaseURL.path(percentEncoded: false)).write { db in
                try db.execute(sql: "UPDATE media_asset SET enriched_kind = 'image'")
            }
            try await library.store.setDefaultAuto(DefaultAutoSetting(raw: nil))
            #expect(try await library.store.backgroundReads.renderingEdit(for: id).saved == nil)
        }
    }

    // Validates: APP-116
    /// Choosing the other Auto for RAWs leaves a video's Auto as it is.
    @Test func choosingTheOtherAutoLeavesVideosAlone() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "mov", write: { try Data("v".utf8).write(to: $0) }) { library in
            let values = EditRecipe(exposure: 0.8)
            #expect(try await library.store.applyEnrichmentBatch([Self.result(library.ids[0], recipe: values, library)]) == .applied(count: 1))
            try await library.store.setDefaultAuto(DefaultAutoSetting(raw: .vivid))
            #expect(try await Self.rendered(library) == [library.ids[0]: true])
            #expect(try await library.store.windowReads.editRecipe(for: library.ids[0])?.recipe == values)
        }
    }

    // Validates: APP-116
    /// The Auto button gives a RAW the Auto Settings names, or the one named in its menu, as one
    /// step that keeps the framing; a photo that is not a RAW is offered none by name.
    @MainActor
    @Test func theAutoButtonGivesARAWTheAutoChosen() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "dng", write: RAWFixtures.writeDarkScene) { library in
            let id = library.ids[0]
            let model = library.makeEditModel()
            model.toggleInspector(.edit)
            model.selectAll()
            model.setViewMode(.loupe)
            try await waitUntil { model.editSession.editTarget?.id == id && model.editSession.canEdit }
            #expect(model.editSession.namedAutos == [.normal, .vivid])
            model.editSession.turnPhoto(clockwise: true)
            model.editSession.setEditValue(40, for: .contrast)

            model.editSession.applyAuto(.vivid)
            try await waitUntil { model.editSession.hasSettledEdits }
            let vivid = EditRecipe(quarterTurns: 1).vivid
            #expect(model.editSession.editDraft == vivid)
            #expect(try await library.store.windowReads.editRecipe(for: id)?.recipe == vivid)
            #expect(model.undoMenuState.undoTitle == "Undo Auto")

            model.editSession.applyAuto()
            try await waitUntil { model.editSession.readingAuto == nil && model.editSession.hasSettledEdits }
            #expect(model.editSession.editDraft.auto == .normal && model.editSession.editDraft.exposure > 0)
            model.setDefaultAuto(DefaultAutoSetting(raw: .vivid))
            model.editSession.applyAuto()
            try await waitUntil { model.editSession.hasSettledEdits }
            #expect(model.editSession.editDraft == vivid)
        }
        try await withEditableLibrary(fileCount: 1) { library in
            let model = library.makeEditModel()
            model.toggleInspector(.edit)
            model.selectAll()
            try await waitUntil { model.editSession.canEdit }
            #expect(model.editSession.namedAutos.isEmpty)
        }
    }

    // Validates: APP-108
    /// An unedited camera HLG clip enriched while Apply Auto is on gets camera Auto — exactly the
    /// values the Edit pane's Auto reads for it — as its recipe, and its poster is drawn with them
    /// in the same write; it carries no edited mark.
    @Test func anUneditedCameraVideoGetsCameraAutoAsItsRecipe() async throws {
        let clip = try makeTestDirectory().appending(path: "camera.mov")
        try await AutoAdjustmentFixtures.writeClip(to: clip, stops: AutoAdjustmentFixtures.cameraDaylightStops, hlg: true)
        try await withEditableLibrary(fileCount: 1, fileExtension: "mov", write: { try FileManager.default.copyItem(at: clip, to: $0) }) { library in
            let id = library.ids[0]
            let reading = try await VideoAutoAdjustment.read(id.fileURL, recipe: .neutral)
            #expect(reading.camera != nil && reading.recipe.exposure > 0, "\(reading.recipe)")

            let edit = try await library.store.backgroundReads.renderingEdit(for: id)
            #expect(edit.appliesAuto(to: id.fileURL))
            let result = try await Self.enrich(id, edit: edit, in: library)
            #expect(result.defaultAuto == DefaultAutoSetting() && result.rendering != nil)
            #expect(result.defaultAutoRecipe == reading.recipe)

            #expect(await library.store.applyEnrichmentBatch([result]) == .applied(count: 1))
            let detail = try #require(try await library.store.windowReads.mediaTileDetails(for: [id])[id])
            #expect(detail.editRecipe == reading.recipe && detail.renderedRevision == 1 && detail.editIsDefaultAuto)
            #expect(!MediaAssetTilePresentation.isEdited(detail))
        }
    }

    // Validates: APP-108
    /// Apply Auto reads only a camera's neutral HDR video: a clip carrying Dolby Vision (a phone's,
    /// finished) and an SDR clip get no reading and keep no recipe. The Edit pane follows Auto for
    /// a RAW and a video, never for another still.
    @Test func autoIsAppliedByDefaultOnlyToACamerasHDRVideo() async throws {
        let directory = try makeTestDirectory()
        let camera = directory.appending(path: "camera.mov")
        try await AutoAdjustmentFixtures.writeClip(to: camera, stops: AutoAdjustmentFixtures.cameraDaylightStops, hlg: true)
        let phone = directory.appending(path: "phone.mp4")
        var withDolbyVision = GeneratedVideoClip()
        withDolbyVision.picture = .hlgWithDolbyVision
        try await withDolbyVision.write(to: phone)
        let sdr = directory.appending(path: "sdr.mov")
        try await AutoAdjustmentFixtures.writeClip(to: sdr, stops: AutoAdjustmentFixtures.underexposedStops, hlg: false)

        #expect(try await VideoAutoAdjustment.defaultAutoReading(camera)?.camera != nil)
        #expect(try await VideoAutoAdjustment.defaultAutoReading(phone) == nil)
        #expect(try await VideoAutoAdjustment.defaultAutoReading(sdr) == nil)
        #expect(DefaultAuto.covers(camera) && DefaultAuto.covers(phone))
        #expect(DefaultAuto.covers(EditPhotoFacts(isRAW: true, asShotTemperature: nil, asShotTint: nil)))
        var video = EditPhotoFacts.still
        video.isVideo = true
        #expect(DefaultAuto.covers(video) && !DefaultAuto.covers(EditPhotoFacts.still))
    }

    // Validates: APP-109
    /// Turning Apply Auto on releases a rendered unedited video no phone maker recorded, so
    /// enrichment applies camera Auto to it, and leaves a phone's video and an edited one alone.
    @Test func turningTheSettingOnReleasesCameraVideos() async throws {
        try await withEditableLibrary(fileCount: 3, fileExtension: "mov", write: { try Data("v".utf8).write(to: $0) }) { library in
            let (camera, phone, edited) = (library.ids[0], library.ids[1], library.ids[2])
            try await library.store.setDefaultAuto(DefaultAutoSetting.off)
            _ = try await library.store.setEditRecipe(EditRecipe(exposure: 1), for: edited)
            let queue = try makeTestDatabaseQueue(path: library.databaseURL.path(percentEncoded: false))
            try await queue.write { db in
                try db.execute(sql: "UPDATE media_asset SET rendered_source_size = 1, rendered_source_mtime = 1")
                try db.execute(sql: """
                INSERT INTO asset_metadata (library_root_id, relative_path, camera_make)
                SELECT library_root_id, relative_path, CASE relative_path WHEN ? THEN 'Apple' ELSE 'Sony' END FROM media_asset
                """, arguments: [phone.relativePath.rawValue])
            }
            try await library.store.setDefaultAuto(DefaultAutoSetting())
            let rendered = try await Self.rendered(library)
            #expect(rendered == [camera: false, phone: true, edited: true])
        }
    }

    /// The rendering of `id` enriched as the coordinator enriches it, with `edit`.
    private static func enrich(_ id: MediaAssetID, edit: RenderingEdit, in library: EditableLibrary) async throws -> EnrichmentResult {
        let enricher = MediaEnricher.live(
            thumbnailDirectory: library.thumbnailDirectory,
            readinessChecker: TestEnrichmentReadinessChecker(result: .materialized)
        )
        let facts = try sourceFacts(id)
        let outcome = await enricher.enrich(id, .localFile(id.fileURL), facts.size, facts.mtime, [.rendering], edit)
        guard case let .complete(result) = outcome else {
            Issue.record("expected .complete, got \(outcome)")
            throw ImageRenderer.RenderError.renderFailed
        }
        return result
    }

    /// A rendering of `id` as enrichment reports one that applied Auto's `recipe`.
    private static func result(_ id: MediaAssetID, recipe: EditRecipe, _ library: EditableLibrary) throws -> EnrichmentResult {
        try result(id, decidedUnder: DefaultAutoSetting(), autoRecipe: recipe, library)
    }

    /// A rendering of `id` at `revision`, decided under the setting `decidedUnder`.
    private static func result(
        _ id: MediaAssetID,
        decidedUnder setting: DefaultAutoSetting,
        revision: Int64 = 0,
        autoRecipe: EditRecipe? = nil,
        _: EditableLibrary
    ) throws -> EnrichmentResult {
        let facts = try sourceFacts(id)
        return EnrichmentResult(
            id: id,
            metadata: nil,
            rendering: EnrichedRendering(thumbnailPath: nil),
            sourceSize: facts.size,
            sourceMTimeSeconds: facts.mtime,
            contentHash: nil,
            editRevision: revision,
            defaultAuto: setting,
            defaultAutoRecipe: autoRecipe
        )
    }

    /// The size and modification second the catalog holds for `id`'s file.
    private static func sourceFacts(_ id: MediaAssetID) throws -> (size: Int64, mtime: Int) {
        let attributes = try FileManager.default.attributesOfItem(atPath: id.fileURL.path(percentEncoded: false))
        let size = try #require(attributes[.size] as? NSNumber).int64Value
        let modified = try #require(attributes[.modificationDate] as? Date)
        return (size, Int(modified.timeIntervalSince1970.rounded(.down)))
    }

    /// Which of the library's rows hold a rendering.
    private static func rendered(_ library: EditableLibrary) async throws -> [MediaAssetID: Bool] {
        let queue = try makeTestDatabaseQueue(path: library.databaseURL.path(percentEncoded: false))
        let rows = try await queue.read { db in
            try Row.fetchAll(db, sql: "SELECT relative_path, rendered_source_size FROM media_asset").map {
                ($0["relative_path"] as String, ($0["rendered_source_size"] as Int64?) != nil)
            }
        }
        return Dictionary(uniqueKeysWithValues: rows.compactMap { path, rendered in
            library.ids.first { $0.relativePath.rawValue == path }.map { ($0, rendered) }
        })
    }
}
