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

    /// The mean of a frame's channels, 0…1, read as 8-bit sRGB.
    private static func meanBrightness(_ image: CGImage) throws -> Double {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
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
            generator.videoComposition = try await VideoEditComposition.make(for: asset, recipe: recipe)
        }
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    // Validates: APP-099
    @Test("A recipe that changes no pixel — neutral, or only a trim — draws the video as recorded")
    func neutralOrTrimOnlyNeedsNoComposition() async throws {
        let asset = try await Self.clip()
        #expect(try await VideoEditComposition.make(for: asset, recipe: .neutral) == nil)
        #expect(try await VideoEditComposition.make(for: asset, recipe: EditRecipe(trimStart: 0.5, trimEnd: 1.5)) == nil)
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
        let turned = try #require(try await VideoEditComposition.make(for: asset, recipe: EditRecipe(quarterTurns: 1)))
        #expect(turned.renderSize == CGSize(width: 48, height: 64))
        let frame = try await Self.frame(asset.url, recipe: EditRecipe(quarterTurns: 1))
        #expect(frame.width == 48 && frame.height == 64)
        let cropped = try #require(try await VideoEditComposition.make(
            for: asset, recipe: EditRecipe(crop: EditCrop(left: 0, top: 0, width: 0.5, height: 1))
        ))
        #expect(cropped.renderSize == CGSize(width: 32, height: 48))
    }

    // Validates: APP-099
    @Test("An HLG video's edit stays HLG: the composition and its frames keep the source's transfer")
    func hlgStaysHLG() async throws {
        let asset = try await Self.clip(hdr: true)
        let composition = try #require(try await VideoEditComposition.make(for: asset, recipe: EditRecipe(exposure: 0.5)))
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
            asset.url, recipe: EditRecipe(exposure: 1, quarterTurns: 1), removingLocation: false, to: output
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
            of: asset.url, recipe: EditRecipe(exposure: 1, quarterTurns: 1, trimStart: 0.5), longEdge: 256
        ))
        #expect(poster.width == 48 && poster.height == 64)
        let original = try await Self.meanBrightness(Self.frame(asset.url, at: 0.5))
        #expect(try Self.meanBrightness(poster) > original * 1.25)
    }

    // Validates: APP-099
    @Test("A trimmed but otherwise unedited export is still copied without re-encoding")
    func trimOnlyExportIsPassthrough() async throws {
        let asset = try await Self.clip()
        let output = try makeTestDirectory().appending(path: "trimmed.mov")
        try await MediaFileWriter.writeVideo(
            asset.url, recipe: EditRecipe(trimStart: 0.5, trimEnd: 1.5), removingLocation: false, to: output
        )
        let source = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let copied = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
        let sourceCodec = try await source.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType)
        let copiedCodec = try await copied.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType)
        #expect(copiedCodec == sourceCodec)
    }
}
