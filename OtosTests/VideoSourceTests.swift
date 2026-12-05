import AVFoundation
import Foundation
import MediaMetadata
@testable import OtosKit
import Testing

/// The source stage and the Edit pane's Source line (ADR 0071, `docs/design/edit-panel.md`):
/// what a video's recording is — a log encoding, neutral camera HLG, finished HDR or SDR — is
/// detected from the file, the person's override is the recipe's only record of it, and
/// everything that draws the video follows it. Generated clips only.
@Suite(.testScope)
@MainActor
struct VideoSourceTests {
    static let sLog3 = LogEncoding(curve: .sLog3, gamut: .sGamut3Cine)
    static let hlg = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
    static let pq = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
    static let sdr = kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String

    // Validates: APP-106
    /// Each category from the file's facts: a recorded log encoding wins; HDR carrying Dolby
    /// Vision, PQ, or HDR from a phone maker is finished; any other HLG is a camera's neutral
    /// HLG; everything else is SDR.
    @Test func eachSourceIsDetectedFromTheFilesFacts() {
        func detected(_ transfer: String?, log: LogEncoding? = nil, dolbyVision: Bool = false, make: String? = nil) -> VideoSource {
            VideoSource.detected(logEncoding: log, transferFunction: transfer, carriesDolbyVision: dolbyVision, cameraMake: make)
        }
        #expect(detected(Self.sdr, log: Self.sLog3, make: "Sony") == .log(Self.sLog3))
        let appleLog = LogEncoding(curve: .appleLog, gamut: .rec2020)
        #expect(detected(Self.hlg, log: appleLog, make: "Apple") == .log(appleLog))
        #expect(detected(Self.hlg, make: "Sony") == .neutral)
        #expect(detected(Self.hlg) == .neutral, "a clip naming no maker is a camera's")
        #expect(detected(Self.hlg, dolbyVision: true) == .finished)
        #expect(detected(Self.hlg, dolbyVision: true, make: "Sony") == .finished)
        #expect(detected(Self.hlg, make: "Apple") == .finished)
        #expect(detected(Self.hlg, make: " samsung ") == .finished)
        #expect(detected(Self.hlg, make: "Google") == .finished)
        #expect(detected(Self.hlg, make: "HUAWEI") == .finished)
        #expect(detected(Self.pq, make: "Canon") == .finished, "PQ is display-referred: already rendered")
        #expect(detected(Self.sdr, make: "Apple") == .sdr, "a phone's SDR clip is SDR, for Auto to fit")
        #expect(detected(Self.sdr) == .sdr)
        #expect(detected(nil) == .sdr)
    }

    // Validates: APP-106
    /// The facts come from the file: a camera's HLG, the same with Dolby Vision, the same
    /// from an iPhone, SDR and a Sony log clip.
    @Test func aClipsTrackFactsNameItsSource() async throws {
        let directory = try makeTestDirectory()
        func source(_ clip: GeneratedVideoClip, _ name: String) async throws -> VideoSource {
            let url = directory.appending(path: name)
            try await clip.write(to: url)
            return try await VideoTrackFacts.read(AVURLAsset(url: url)).detectedSource
        }
        #expect(try await source(GeneratedVideoClip(), "camera.mp4") == .neutral)
        var dolbyVision = GeneratedVideoClip()
        dolbyVision.picture = .hlgWithDolbyVision
        #expect(try await source(dolbyVision, "graded.mp4") == .finished)
        var phone = GeneratedVideoClip()
        phone.fileType = .mov
        phone.make = "Apple"
        #expect(try await source(phone, "phone.mov") == .finished)
        var sdr = GeneratedVideoClip()
        sdr.picture = .sdr
        #expect(try await source(sdr, "sdr.mp4") == .sdr)
        #expect(try await VideoTrackFacts.read(AVURLAsset(url: LogFootageCompositionTests.sonyClip())).detectedSource == .log(Self.sLog3))
    }

    // Validates: APP-104
    /// An override is stored as one string under `source`; a recipe without it is Automatic.
    @Test func anOverrideRoundTripsThroughTheRecipe() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let cases: [(VideoSourceChoice, String)] = [
            (.log(Self.sLog3), #""source":"sLog3\/sGamut3Cine""#),
            (.log(LogEncoding(curve: .vLog, gamut: nil)), #""source":"vLog""#),
            (.neutral, #""source":"neutral""#),
            (.finished, #""source":"finished""#),
        ]
        for (choice, stored) in cases {
            let recipe = EditRecipe(exposure: 1, source: choice)
            let json = try String(decoding: encoder.encode(recipe), as: UTF8.self)
            #expect(json.contains(stored), "\(json)")
            #expect(try JSONDecoder().decode(EditRecipe.self, from: Data(json.utf8)) == recipe)
        }
        #expect(try JSONDecoder().decode(EditRecipe.self, from: Data(#"{"exposure":1}"#.utf8)).source == nil)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EditRecipe.self, from: Data(#"{"source":"sideways"}"#.utf8))
        }
    }

    // Validates: APP-104
    /// An override is how the recording is read, not an edit of its pixels: an export with no
    /// other edit is the original, and the video's products follow the override.
    @Test func anOverrideIsNoPixelEditButMakesTheProductsStale() {
        let neutral = EditRecipe(source: .neutral)
        #expect(!neutral.editsPixels)
        #expect(!neutral.isNeutral)
        #expect(!CatalogStore.videoProductsStayCurrent(isVideo: true, previous: .neutral, next: neutral))
        #expect(CatalogStore.videoProductsStayCurrent(isVideo: true, previous: neutral, next: EditRecipe(trimStart: 1, source: .neutral)))
        #expect(EditRecipe(exposure: 1, source: .finished).autoBase == EditRecipe(source: .finished), "Auto keeps the source")
    }

    // Validates: APP-104
    /// The override decides over the detection, and only a log source is converted.
    @Test func theOverrideDecidesOverTheDetection() {
        #expect(VideoSource.log(Self.sLog3).overridden(by: nil) == .log(Self.sLog3))
        #expect(VideoSource.log(Self.sLog3).overridden(by: .neutral) == .neutral)
        #expect(VideoSource.finished.overridden(by: .neutral) == .neutral)
        #expect(VideoSource.neutral.overridden(by: .finished) == .finished)
        #expect(VideoSource.sdr.overridden(by: .log(LogEncoding(curve: .vLog, gamut: .vGamut))) == .log(LogEncoding(curve: .vLog, gamut: .vGamut)))
        #expect(LogConversion(.log(Self.sLog3)) == LogConversion(curve: .sLog3, gamut: .sGamut3Cine))
        #expect(LogConversion(.neutral) == nil)
        #expect(LogConversion(.finished) == nil)
        #expect(LogConversion(.sdr) == nil)
    }

    // Validates: APP-104
    /// The Source menu's items map to their override and back (Automatic is the recipe's nil),
    /// every source is named as the line shows it, and every curve the conversion knows is
    /// offered.
    @Test func theMenusItemsMapToTheOverrideAndAreNamedAsTheLineShowsThem() {
        let choices: [VideoSourceChoice?] = [nil, .log(Self.sLog3), .neutral, .finished]
        let selections: [VideoSourceMenuSelection] = [.automatic, .log(Self.sLog3), .neutral, .finished]
        for (choice, selection) in zip(choices, selections) {
            #expect(VideoSourceMenuSelection(choice) == selection)
            #expect(selection.choice == choice)
        }

        #expect(VideoSourcePresentation.name(LogEncoding(curve: .sLog3, gamut: .sGamut3Cine)) == "Sony S-Log3 / S-Gamut3.Cine")
        #expect(VideoSourcePresentation.name(LogEncoding(curve: .sLog3, gamut: nil)) == "Sony S-Log3 / S-Gamut3.Cine")
        #expect(VideoSourcePresentation.name(LogEncoding(curve: .canonLog3, gamut: .cinemaGamut)) == "Canon Log 3 / Cinema Gamut")
        #expect(VideoSourcePresentation.name(LogEncoding(curve: .appleLog, gamut: .rec2020)) == "Apple Log")
        #expect(VideoSourcePresentation.name(LogEncoding(curve: .appleLog, gamut: .appleWideGamut)) == "Apple Log 2")
        #expect(VideoSourcePresentation.name(LogEncoding(curve: .fLog2, gamut: .fGamutC)) == "Fujifilm F-Log2 C")
        #expect(VideoSourcePresentation.name(.log(Self.sLog3)) == "Sony S-Log3 / S-Gamut3.Cine")
        #expect(VideoSourcePresentation.name(.neutral) == "Neutral HLG")
        #expect(VideoSourcePresentation.name(.finished) == "Finished")
        #expect(VideoSourcePresentation.name(.sdr) == "SDR")
        #expect(VideoSourcePresentation.automaticName(detected: .finished) == "Finished")
        #expect(VideoSourcePresentation.automaticName(detected: nil) == "Automatic", "nothing claimed before the file is read")
        // Every curve the conversion knows is offered.
        let offered = Set(VideoSourcePresentation.makers.flatMap(\.encodings).map(\.curve))
        #expect(offered == Set(LogCurve.allCases))
    }

    // Validates: APP-104
    /// A log clip opens with its detected source and draws converted; Neutral HLG draws the
    /// recording and saves as one step; Automatic draws it converted again.
    @Test func theSourceLineDrivesThePlayerAndSavesAsOneStep() async throws {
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
            try await waitUntil { model.editSession.editPhotoFacts?.videoSource != nil }
            #expect(model.editSession.editPhotoFacts?.videoSource == .log(Self.sLog3))
            try await waitUntil { model.loupeVideoState?.id == id }
            #expect(model.loupeVideoState?.player.currentItem?.videoComposition?.colorTransferFunction
                == AVVideoTransferFunction_ITU_R_2100_HLG, "an unedited log clip plays converted")

            model.editSession.setSource(.neutral)
            #expect(model.loupeVideoState?.player.currentItem?.videoComposition == nil, "Neutral HLG plays the recording")
            try await waitUntil { model.editSession.hasSettledEdits }
            #expect(try await library.store.windowReads.editRecipe(for: id)?.recipe == EditRecipe(source: .neutral))
            #expect(model.undoMenuState.undoTitle == "Undo Source")

            model.editSession.setSource(nil)
            #expect(model.loupeVideoState?.player.currentItem?.videoComposition != nil, "Automatic converts again")
        }
    }

    // Validates: APP-104
    @Test func anUntaggedClipOverriddenAsALogEncodingIsComposedAsIt() async throws {
        let asset = try await AVURLAsset(url: LogFootageCompositionTests.untaggedClip())
        let chosen = EditRecipe(source: .log(LogEncoding(curve: .vLog, gamut: .vGamut)))
        let composition = try #require(try await VideoEditComposition.make(for: asset, recipe: chosen))
        #expect(composition.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG)
        let sony = try await AVURLAsset(url: LogFootageCompositionTests.sonyClip())
        #expect(try await VideoEditComposition.make(for: sony, recipe: EditRecipe(source: .neutral)) == nil)
        #expect(try await VideoEditComposition.make(for: sony, recipe: EditRecipe(source: .finished)) == nil)
    }
}
