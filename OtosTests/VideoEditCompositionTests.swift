import AVFoundation
import CoreImage
import Foundation
@testable import OtosKit
import Testing

/// A video's edit applied to its frames (ADR 0036, issue #7): the same recipe, through the
/// same Core Image chain a still uses, wherever a frame of the video is drawn — the player,
/// a poster frame, an export. Generated clips only.
@Suite(.testScope)
@MainActor
struct VideoEditCompositionTests {
    private static func clip(width: Int = 64, height: Int = 48, hdr: Bool = false) async throws -> AVURLAsset {
        let url = try makeTestDirectory().appending(path: hdr ? "clip-hlg.mov" : "clip.mov")
        try await FirstLaunchFootprintTests.writeVideo(to: url, width: width, height: height, hdr: hdr)
        return AVURLAsset(url: url)
    }

    /// A frame's pixels as 8-bit sRGB RGBA, row by row.
    private static func rgba(_ image: CGImage) throws -> [UInt8] {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    /// The mean of a frame's channels, 0…1, read as 8-bit sRGB.
    private static func meanBrightness(_ image: CGImage) throws -> Double {
        let width = image.width, height = image.height
        let pixels = try rgba(image)
        var sum = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            sum += Int(pixels[index]) + Int(pixels[index + 1]) + Int(pixels[index + 2])
        }
        return Double(sum) / Double(width * height * 3 * 255)
    }

    /// The frame at `seconds` of the video at `url`, drawn through `recipe`'s composition
    /// (as recorded when nil). Made from the URL here, so the generator is this call's own.
    private static func frame(_ url: URL, recipe: EditRecipe? = nil, at seconds: Double = 0.5) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        if let recipe {
            generator.videoComposition = try await VideoEditComposition.make(for: asset, recipe: recipe, defaultLook: false)
        }
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    // Validates: APP-099
    @Test("A recipe that changes no pixel — neutral, or only a trim — draws the video as recorded")
    func neutralOrTrimOnlyNeedsNoComposition() async throws {
        let asset = try await Self.clip()
        #expect(try await VideoEditComposition.make(for: asset, recipe: .neutral, defaultLook: false) == nil)
        #expect(try await VideoEditComposition.make(for: asset, recipe: EditRecipe(trimStart: 0.5, trimEnd: 1.5), defaultLook: false) == nil)
        #expect(!EditRecipe(trimStart: 0.5).editsPixels)
        #expect(EditRecipe(exposure: 0.5).editsPixels)
        #expect(EditRecipe(quarterTurns: 1).editsPixels)
    }

    // Validates: APP-099
    @Test("A video's exposure brightens every composed frame, as it does a still")
    func exposureBrightensFrames() async throws {
        let asset = try await Self.clip()
        let original = try await Self.meanBrightness(Self.frame(asset.url))
        let edited = try await Self.meanBrightness(Self.frame(asset.url, recipe: EditRecipe(exposure: 1)))
        #expect(edited > original * 1.25)
    }

    // Validates: APP-099
    @Test("Turns and crop set the composed video's size, as they set a still's")
    func geometrySetsRenderSize() async throws {
        let asset = try await Self.clip(width: 64, height: 48)
        let turned = try #require(try await VideoEditComposition.make(for: asset, recipe: EditRecipe(quarterTurns: 1), defaultLook: false))
        #expect(turned.renderSize == CGSize(width: 48, height: 64))
        let frame = try await Self.frame(asset.url, recipe: EditRecipe(quarterTurns: 1))
        #expect(frame.width == 48 && frame.height == 64)
        let cropped = try #require(try await VideoEditComposition.make(
            for: asset, recipe: EditRecipe(crop: EditCrop(left: 0, top: 0, width: 0.5, height: 1)), defaultLook: false
        ))
        #expect(cropped.renderSize == CGSize(width: 32, height: 48))
    }

    // Validates: APP-099
    @Test("An HLG video's edit stays HLG: the composition and its frames keep the source's transfer")
    func hlgStaysHLG() async throws {
        let asset = try await Self.clip(hdr: true)
        let composition = try #require(try await VideoEditComposition.make(for: asset, recipe: EditRecipe(exposure: 0.5), defaultLook: false))
        #expect(composition.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG)
        #expect(composition.colorPrimaries == AVVideoColorPrimaries_ITU_R_2020)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.dynamicRangePolicy = .matchSource
        let frame = try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        #expect(frame.colorSpace?.name == CGColorSpace.itur_2100_HLG)
    }

    // Validates: APP-099
    @Test("An export of an edited video carries the edit: its frames brighter, its size turned")
    func exportCarriesTheEdit() async throws {
        let asset = try await Self.clip(width: 64, height: 48)
        let output = try makeTestDirectory().appending(path: "edited.mov")
        try await MediaFileWriter.writeVideo(
            asset.url, recipe: EditRecipe(exposure: 1, quarterTurns: 1), defaultLook: false, removingLocation: false, to: output
        )
        let exported = AVURLAsset(url: output)
        let track = try #require(try await exported.loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 48, height: 64))
        let original = try await Self.meanBrightness(Self.frame(asset.url))
        let edited = try await Self.meanBrightness(Self.frame(output))
        #expect(edited > original * 1.25)
    }

    // Validates: APP-099
    @Test("An edited video's poster is the first frame of its range, drawn through its edit")
    func posterCarriesTheEdit() async throws {
        let asset = try await Self.clip(width: 64, height: 48)
        let poster = try #require(try await VideoEditComposition.poster(
            of: asset.url, recipe: EditRecipe(exposure: 1, quarterTurns: 1, trimStart: 0.5), defaultLook: false, longEdge: 256
        ))
        #expect(poster.width == 48 && poster.height == 64)
        let original = try await Self.meanBrightness(Self.frame(asset.url, at: 0.5))
        #expect(try Self.meanBrightness(poster) > original * 1.25)
    }

    // MARK: - A frame stored on its side (issue #35)

    /// The turns a recorded track's `preferredTransform` carries, in AVFoundation's
    /// top-left-origin space, each with the translation that keeps the frame in place: a
    /// phone held upright (a quarter turn clockwise), held the other way up (a quarter
    /// turn counterclockwise), and upside down (a half turn), for a 160×96 stored frame.
    nonisolated static let recordedTurns: [(name: String, transform: CGAffineTransform)] = [
        ("quarter turn clockwise", CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 96, ty: 0)),
        ("quarter turn counterclockwise", CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 160)),
        ("half turn", CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 160, ty: 96)),
    ]

    /// A 160×96 SDR clip whose track carries `transform`. Its picture is a diagonal ramp,
    /// which every turn or flip but the right one changes.
    private static func turnedClip(_ transform: CGAffineTransform) async throws -> URL {
        let url = try makeTestDirectory().appending(path: "turned.mov")
        var clip = GeneratedVideoClip()
        clip.picture = .sdr
        clip.fileType = .mov
        clip.width = 160
        clip.height = 96
        clip.withSound = false
        clip.transform = transform
        try await clip.write(to: url)
        return url
    }

    /// The frame at `seconds` as AVFoundation displays the recorded video: its track's
    /// preferred transform applied.
    private static func uprightFrame(_ url: URL, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    /// The mean absolute difference of two frames' channels, 0…1, read as 8-bit sRGB; nil
    /// when their sizes differ.
    private static func difference(_ first: CGImage, _ second: CGImage) throws -> Double? {
        guard first.width == second.width, first.height == second.height else {
            return nil
        }
        let one = try rgba(first), other = try rgba(second)
        var sum = 0
        for index in stride(from: 0, to: one.count, by: 4) {
            for channel in 0 ..< 3 {
                sum += abs(Int(one[index + channel]) - Int(other[index + channel]))
            }
        }
        return Double(sum) / Double(first.width * first.height * 3 * 255)
    }

    /// Upright, a frame through the composing recipe differs from AVFoundation's by at most
    /// 0.005 (measured); turned or flipped, by 0.09 or more.
    private static let neutralDifference = 0.02

    // Validates: APP-099
    @Test(
        "A video recorded on its side is drawn upright through its edit, as AVFoundation displays it",
        arguments: recordedTurns.map(\.name)
    )
    func turnedRecordingIsComposedUpright(turn: String) async throws {
        let transform = try #require(Self.recordedTurns.first { $0.name == turn }?.transform)
        let url = try await Self.turnedClip(transform)
        let upright = try await Self.uprightFrame(url, at: 0.5)
        let composed = try await Self.frame(url, recipe: EditRecipe(exposure: 0.01))
        let difference = try #require(
            try Self.difference(upright, composed),
            "composed \(composed.width)×\(composed.height), upright \(upright.width)×\(upright.height)"
        )
        #expect(difference < Self.neutralDifference, "\(turn): differs from the upright frame by \(difference)")
    }

    // Validates: APP-099
    @Test(
        "An edited video recorded on its side has an upright poster and exports upright",
        arguments: recordedTurns.map(\.name)
    )
    func turnedRecordingPostersAndExportsUpright(turn: String) async throws {
        let transform = try #require(Self.recordedTurns.first { $0.name == turn }?.transform)
        let url = try await Self.turnedClip(transform)
        let recipe = EditRecipe(exposure: 0.01)
        let first = try await Self.uprightFrame(url, at: 0)
        let poster = try #require(try await VideoEditComposition.poster(of: url, recipe: recipe, defaultLook: false, longEdge: 256))
        let posterDifference = try #require(try Self.difference(first, poster))
        #expect(posterDifference < Self.neutralDifference, "\(turn): the poster differs by \(posterDifference)")

        let output = try makeTestDirectory().appending(path: "turned-edited.mov")
        try await MediaFileWriter.writeVideo(url, recipe: recipe, defaultLook: false, removingLocation: false, to: output)
        let exported = try await Self.uprightFrame(output, at: 0.5)
        let middle = try await Self.uprightFrame(url, at: 0.5)
        let exportDifference = try #require(try Self.difference(middle, exported))
        #expect(exportDifference < Self.neutralDifference, "\(turn): the export differs by \(exportDifference)")
    }

    // Validates: APP-099
    @Test("A trimmed but otherwise unedited export is still copied without re-encoding")
    func trimOnlyExportIsPassthrough() async throws {
        let asset = try await Self.clip()
        let output = try makeTestDirectory().appending(path: "trimmed.mov")
        try await MediaFileWriter.writeVideo(
            asset.url, recipe: EditRecipe(trimStart: 0.5, trimEnd: 1.5), defaultLook: false, removingLocation: false, to: output
        )
        let source = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let copied = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
        let sourceCodec = try await source.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType)
        let copiedCodec = try await copied.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType)
        #expect(copiedCodec == sourceCodec)
    }
}
