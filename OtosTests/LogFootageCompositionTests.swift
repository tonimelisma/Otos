import AVFoundation
import CoreImage
import Foundation
import MediaMetadata
@testable import OtosKit
import Testing

/// A log clip is drawn converted to HLG everywhere a video's frames are drawn — the player,
/// the poster frame, an edited export — through the composition that draws a video's edit,
/// below the edit (ADR 0066, ADR 0065). An unedited export copies the original. Generated
/// clips only.
@Suite(.testScope)
struct LogFootageCompositionTests {
    static let scenes: [SIMD3<Double>] = [[0.18, 0.18, 0.18], [0.9, 0.9, 0.9], [0.6, 0.25, 0.08], [0.05, 0.12, 0.3]]

    /// A Sony S-Log3 / S-Gamut3.Cine clip of `scenes`, tagged as the camera tags it.
    static func sonyClip() async throws -> URL {
        let url = try makeTestDirectory().appending(path: "C0001.mov")
        let signals = scenes.map { scene in
            SIMD3<Float>(
                Float(MakerLogCurves.signal(.sLog3, value: MakerLogCurves.encode(.sLog3, scene.x), fullRange: false)),
                Float(MakerLogCurves.signal(.sLog3, value: MakerLogCurves.encode(.sLog3, scene.y), fullRange: false)),
                Float(MakerLogCurves.signal(.sLog3, value: MakerLogCurves.encode(.sLog3, scene.z), fullRange: false))
            )
        }
        try await LogClipFixtures.write(
            to: url, signals: signals, tagging: .sony(gammaEquation: "s-log3-cine", colorPrimaries: "s-gamut3-cine")
        )
        return url
    }

    /// The same patches without any log tag: a clip Otos cannot know is log.
    static func untaggedClip() async throws -> URL {
        let url = try makeTestDirectory().appending(path: "untagged.mov")
        try await LogClipFixtures.write(to: url, signals: scenes.map { _ in SIMD3(repeating: 0.4) }, tagging: .untagged)
        return url
    }

    // Validates: APP-103
    @Test func theTrackFactsCarryTheFilesLogEncodingAndRange() async throws {
        let facts = try await VideoTrackFacts.read(AVURLAsset(url: Self.sonyClip()))
        #expect(facts.logEncoding == LogEncoding(curve: .sLog3, gamut: .sGamut3Cine))
        #expect(!facts.fullRange)
        let untagged = try await VideoTrackFacts.read(AVURLAsset(url: Self.untaggedClip()))
        #expect(untagged.logEncoding == nil)
    }

    // Validates: APP-103
    @Test func aLogClipIsComposedToHLGEvenUnedited() async throws {
        let asset = try await AVURLAsset(url: Self.sonyClip())
        let composition = try #require(try await VideoEditComposition.make(for: asset, recipe: .neutral, defaultLook: false))
        #expect(composition.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG)
        #expect(composition.colorPrimaries == AVVideoColorPrimaries_ITU_R_2020)
        #expect(composition.colorYCbCrMatrix == AVVideoYCbCrMatrix_ITU_R_2020)
        // A clip that is not known to be log is still drawn as recorded.
        #expect(try await VideoEditComposition.make(for: AVURLAsset(url: Self.untaggedClip()), recipe: .neutral, defaultLook: false) == nil)
    }

    // Validates: APP-103
    /// The composed frames are the clip's scene reflectances in HLG, as `LogConversion` makes
    /// them, within ProRes's and the half-float pipeline's precision.
    @Test func aLogClipsComposedFramesAreItsHLGConversion() async throws {
        let asset = try await AVURLAsset(url: Self.sonyClip())
        let composition = try #require(try await VideoEditComposition.make(for: asset, recipe: .neutral, defaultLook: false))
        let patches = try await Self.composedPatches(asset, composition: composition)
        let matrix = LogConversion.sceneToHLGScene(.sGamut3Cine)
        var largest = 0.0
        for (scene, actual) in zip(Self.scenes, patches) {
            let e = matrix * scene
            for channel in 0 ..< 3 {
                largest = max(largest, abs(Double(actual[channel]) - HLG.oetf(min(max(e[channel], 0), 1))))
            }
        }
        #expect(largest < 0.01)
    }

    // Validates: APP-103
    /// The edit acts on the converted picture: an exposure lifts the converted grey.
    @Test func anEditActsOnTheConvertedPicture() async throws {
        let asset = try await AVURLAsset(url: Self.sonyClip())
        let neutral = try #require(try await VideoEditComposition.make(for: asset, recipe: .neutral, defaultLook: false))
        let brighter = try #require(try await VideoEditComposition.make(for: asset, recipe: EditRecipe(exposure: 1), defaultLook: false))
        let grey = try await Self.composedPatches(asset, composition: neutral)[0].x
        let lifted = try await Self.composedPatches(asset, composition: brighter)[0].x
        #expect(abs(Double(grey) - HLG.oetf(LogConversion.referenceWhiteGain * 0.18)) < 0.01)
        #expect(lifted > grey + 0.05)
    }

    // Validates: APP-103
    /// An unedited log clip's poster is its converted first frame; a clip not known to be
    /// log has no poster of Otos's own (its thumbnail is QuickLook's).
    @Test func anUneditedLogClipHasAConvertedPosterAndAnUntaggedOneNone() async throws {
        let poster = try #require(try await VideoEditComposition.poster(of: Self.sonyClip(), recipe: .neutral, defaultLook: false, longEdge: 256))
        #expect(poster.width == LogClipFixtures.patchWidth * Self.scenes.count)
        #expect(try await VideoEditComposition.poster(of: Self.untaggedClip(), recipe: .neutral, defaultLook: false, longEdge: 256) == nil)
    }

    // Validates: APP-103
    /// An unedited export copies the original: no re-encode, no conversion; the writer
    /// writes nothing and says the original is the file.
    @Test func anUneditedLogClipExportsAsRecorded() async throws {
        let original = try await Self.sonyClip()
        let written = try makeTestDirectory().appending(path: "export.mov")
        let result = try await MediaFileWriter.writeVideo(original, recipe: .neutral, defaultLook: false, removingLocation: false, to: written)
        #expect(result == .original)
        #expect(!FileManager.default.fileExists(atPath: written.path(percentEncoded: false)))
    }

    // Validates: APP-103
    /// An edited export of a log clip is the converted, edited picture: HLG BT.2020.
    @Test func anEditedLogClipExportsInHLG() async throws {
        let original = try await Self.sonyClip()
        let written = try makeTestDirectory().appending(path: "export.mov")
        try await MediaFileWriter.writeVideo(original, recipe: EditRecipe(exposure: 0.5), defaultLook: false, removingLocation: false, to: written)
        #expect(try await Self.transferFunction(of: written) == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String))
    }

    // Validates: APP-103
    /// The Edit pane's frame — what the histogram, the white balance picker and the crop
    /// tool read — is a log clip's converted frame, as the player draws it: the grey and
    /// white patches stand further apart than in the flat recording.
    @Test func theEditPanesFrameOfALogClipIsConverted() async throws {
        let url = try await Self.sonyClip()
        let renderer = LiveEditRenderer()
        _ = try await renderer.openVideoFrame(url, at: 0, defaultLook: false)
        let shown = try await renderer.render(url, recipe: .neutral, defaultLook: false).cgImage
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let recorded = try await generator.image(at: .zero).image
        let converted = try Self.patchLuma(shown)
        let flat = try Self.patchLuma(recorded)
        #expect(converted[1] / converted[0] > flat[1] / flat[0] * 1.15, "converted \(converted), recorded \(flat)")
    }

    // MARK: - Support

    /// The mean of each patch's centre pixel's channels in `image`, drawn as 8-bit sRGB.
    static func patchLuma(_ image: CGImage) throws -> [Double] {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let patch = width / scenes.count
        return (0 ..< scenes.count).map { index in
            let offset = ((height / 2) * width + index * patch + patch / 2) * 4
            return (Double(pixels[offset]) + Double(pixels[offset + 1]) + Double(pixels[offset + 2])) / (3 * 255)
        }
    }

    static func transferFunction(of url: URL) async throws -> String? {
        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        let format = try #require(try await track.load(.formatDescriptions).first)
        return CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
    }

    /// The HLG signal at the centre of each patch of the first composed frame, read on a
    /// queue of its own as `LogClipFixtures.firstFrame` reads, for the same reason. It reads
    /// with `copyNextSampleBuffer()`: the output provider of an
    /// `AVAssetReaderVideoCompositionOutput` never delivers a frame (macOS 27.0.1, measured:
    /// the compositor is never asked), though a track output's does.
    @concurrent
    static func composedPatches(_ asset: AVURLAsset, composition: AVVideoComposition) async throws -> [SIMD3<Float>] {
        try await withTaskExecutorPreference(DispatchSerialQueue(label: "net.melisma.Otos.tests.logClipReader")) {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
            ])
            output.videoComposition = composition
            reader.add(output)
            #expect(reader.startReading())
            let sample = try #require(output.copyNextSampleBuffer())
            // The composed buffer is in the composition's space, HLG: read its signal as stored.
            let patches = { () -> [SIMD3<Float>]? in
                guard let buffer = CMSampleBufferGetImageBuffer(sample) else {
                    return nil
                }
                CVPixelBufferLockBaseAddress(buffer, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: Float16.self) else {
                    return nil
                }
                let row = CVPixelBufferGetBytesPerRow(buffer) / MemoryLayout<Float16>.size
                let y = CVPixelBufferGetHeight(buffer) / 2
                return (0 ..< scenes.count).map { patch in
                    let pixel = base + y * row + (patch * LogClipFixtures.patchWidth + LogClipFixtures.patchWidth / 2) * 4
                    return SIMD3(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]))
                }
            }()
            return try #require(patches)
        }
    }
}
