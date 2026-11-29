import AVFoundation
import Foundation
import MediaMetadata
@testable import OtosKit
import Testing

/// The Edit pane's Log line (ADR 0066, `docs/design/edit-panel.md`): Automatic reads what the
/// file records, the person's choice is the recipe's only record of it, and everything that
/// draws the video follows the choice. Generated clips only.
@Suite(.testScope)
@MainActor
struct LogEncodingMenuTests {
    // Validates: APP-104
    @Test func aChoiceIsStoredAsOneStringAndAnOlderRecipeIsAutomatic() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let chosen = EditRecipe(logEncoding: .encoding(LogEncoding(curve: .sLog3, gamut: .sGamut3Cine)))
        #expect(try String(decoding: encoder.encode(chosen), as: UTF8.self).contains(#""logEncoding":"sLog3\/sGamut3Cine""#))
        #expect(try JSONDecoder().decode(EditRecipe.self, from: encoder.encode(chosen)) == chosen)
        let none = try JSONDecoder().decode(EditRecipe.self, from: Data(#"{"logEncoding":"none"}"#.utf8))
        #expect(none.logEncoding == .asRecorded)
        #expect(try JSONDecoder().decode(EditRecipe.self, from: Data(#"{"exposure":1}"#.utf8)).logEncoding == nil)
    }

    // Validates: APP-104
    /// A choice is how the recording is read, not an edit of its pixels: an export with no
    /// other edit is the original, and the video's products follow the choice.
    @Test func aChoiceIsNoPixelEditButMakesTheProductsStale() {
        let none = EditRecipe(logEncoding: .asRecorded)
        #expect(!none.editsPixels)
        #expect(!none.isNeutral)
        #expect(!CatalogStore.videoProductsStayCurrent(isVideo: true, previous: .neutral, next: none))
        #expect(CatalogStore.videoProductsStayCurrent(isVideo: true, previous: none, next: EditRecipe(trimStart: 1, logEncoding: .asRecorded)))
    }

    // Validates: APP-104
    @Test func theConversionFollowsTheChoiceOverTheFile() {
        let recorded = LogEncoding(curve: .sLog3, gamut: .sGamut3Cine)
        #expect(LogConversion(recorded: recorded, choice: nil) == LogConversion(curve: .sLog3, gamut: .sGamut3Cine))
        #expect(LogConversion(recorded: recorded, choice: .asRecorded) == nil)
        #expect(LogConversion(recorded: nil, choice: .encoding(LogEncoding(curve: .vLog, gamut: .vGamut)))
            == LogConversion(curve: .vLog, gamut: .vGamut))
        #expect(LogConversion(recorded: nil, choice: nil) == nil)
    }

    // Validates: APP-104
    @Test func encodingsAreNamedAsTheirMakersNameThem() {
        #expect(LogEncodingPresentation.name(LogEncoding(curve: .sLog3, gamut: .sGamut3Cine)) == "Sony S-Log3 / S-Gamut3.Cine")
        #expect(LogEncodingPresentation.name(LogEncoding(curve: .sLog3, gamut: nil)) == "Sony S-Log3 / S-Gamut3.Cine")
        #expect(LogEncodingPresentation.name(LogEncoding(curve: .canonLog3, gamut: .cinemaGamut)) == "Canon Log 3 / Cinema Gamut")
        #expect(LogEncodingPresentation.name(LogEncoding(curve: .appleLog, gamut: .rec2020)) == "Apple Log")
        #expect(LogEncodingPresentation.name(LogEncoding(curve: .appleLog, gamut: .appleWideGamut)) == "Apple Log 2")
        #expect(LogEncodingPresentation.name(LogEncoding(curve: .fLog2, gamut: .fGamutC)) == "Fujifilm F-Log2 C")
        #expect(LogEncodingPresentation.automaticName(recorded: nil) == "None Detected")
        // Every curve the conversion knows is offered.
        let offered = Set(LogEncodingPresentation.makers.flatMap(\.encodings).map(\.curve))
        #expect(offered == Set(LogCurve.allCases))
    }

    // Validates: APP-104
    /// A log clip opens with its recorded encoding and draws converted; None draws the
    /// recording and saves as one step; Automatic draws it converted again; an untagged clip
    /// chosen as V-Log draws converted.
    @Test func theLogLineDrivesThePlayerAndSavesAsOneStep() async throws {
        let clip = try await LogFootageCompositionTests.sonyClip()
        try await withEditableLibrary(fileCount: 1, fileExtension: "mov", write: {
            try FileManager.default.copyItem(at: clip, to: $0)
        }) { library in
            let id = library.ids[0]
            let model = library.makeEditModel()
            model.toggleInspector(.edit)
            model.selectAll()
            model.setViewMode(.loupe)
            try await waitUntil { model.editSession.editTarget?.id == id && model.editSession.canEdit }
            try await waitUntil { model.editSession.editPhotoFacts?.recordedLogEncoding != nil }
            #expect(model.editSession.editPhotoFacts?.recordedLogEncoding == LogEncoding(curve: .sLog3, gamut: .sGamut3Cine))
            try await waitUntil { model.loupeVideoState?.id == id }
            #expect(model.loupeVideoState?.player.currentItem?.videoComposition?.colorTransferFunction
                == AVVideoTransferFunction_ITU_R_2100_HLG, "an unedited log clip plays converted")

            model.editSession.setLogEncoding(.asRecorded)
            #expect(model.loupeVideoState?.player.currentItem?.videoComposition == nil, "None plays the recording")
            try await waitUntil { model.editSession.hasSettledEdits }
            #expect(try await library.store.windowReads.editRecipe(for: id)?.recipe == EditRecipe(logEncoding: .asRecorded))
            #expect(model.undoMenuState.undoTitle == "Undo Log")

            model.editSession.setLogEncoding(nil)
            #expect(model.loupeVideoState?.player.currentItem?.videoComposition != nil, "Automatic converts again")
        }
    }

    // Validates: APP-104
    @Test func anUntaggedClipChosenAsALogEncodingIsComposedAsIt() async throws {
        let asset = try await AVURLAsset(url: LogFootageCompositionTests.untaggedClip())
        let chosen = EditRecipe(logEncoding: .encoding(LogEncoding(curve: .vLog, gamut: .vGamut)))
        let composition = try #require(try await VideoEditComposition.make(for: asset, recipe: chosen))
        #expect(composition.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG)
        let sony = try await AVURLAsset(url: LogFootageCompositionTests.sonyClip())
        #expect(try await VideoEditComposition.make(for: sony, recipe: EditRecipe(logEncoding: .asRecorded)) == nil)
    }
}
