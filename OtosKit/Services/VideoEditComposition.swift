import AVFoundation
import CoreImage
import Foundation
import OSLog

/// Video edit composition guide
///
/// A video's edit (ADR 0036) is applied to its frames by one `AVVideoComposition`, made
/// here and handed to whatever draws or writes the video: the loupe's player item, an
/// `AVAssetImageGenerator` for a poster frame, an `AVAssetExportSession` for an export or
/// hand-off. Every frame goes through the chain a still goes through
/// (`ImageRenderer.applyingRecipe`), so a video and a photo with the same recipe change in
/// the same way.
///
/// Why a custom compositor rather than `AVVideoComposition(applyingFiltersTo:)`: the
/// filter-based composition keeps the source's render size, and a turn or crop changes
/// it. The compositor reads the recipe from its instruction (`VideoEditInstruction`), so a
/// composition is an immutable value: a new recipe is a new composition, and nothing is
/// shared between the frames AVFoundation renders concurrently but the compositor's
/// thread-safe `CIContext`.
///
/// The composition keeps the source's color primaries, transfer function and matrix, so an
/// HLG video's edit stays HLG and an SDR video's stays SDR (issue #7's "output matches the
/// source"). A recipe that changes no pixel — neutral, or only a trim — needs no
/// composition, and `make` returns nil: the video is drawn as recorded.
nonisolated enum VideoEditComposition {
    /// The composition that draws `asset` with `recipe`, or nil when the recipe changes no
    /// pixel. Throws when the asset's video track cannot be read.
    static func make(for asset: AVAsset, recipe: EditRecipe) async throws -> AVVideoComposition? {
        guard recipe.editsPixels else {
            return nil
        }
        return try await make(for: VideoTrackFacts.read(asset), recipe: recipe)
    }

    /// The composition for a video whose track facts are already read: built at once, so a
    /// player can take a new one for every change of the edit.
    static func make(for track: VideoTrackFacts, recipe: EditRecipe) -> AVVideoComposition? {
        guard recipe.editsPixels else {
            return nil
        }
        var configuration = AVVideoComposition.Configuration()
        configuration.customVideoCompositorClass = VideoEditCompositor.self
        configuration.frameDuration = track.frameDuration
        configuration.renderSize = renderSize(of: recipe, upright: track.uprightSize)
        configuration.colorPrimaries = track.colorPrimaries
        configuration.colorTransferFunction = track.colorTransferFunction
        configuration.colorYCbCrMatrix = track.colorYCbCrMatrix
        configuration.sourceTrackIDForFrameTiming = track.trackID
        configuration.instructions = [VideoEditInstruction(
            timeRange: CMTimeRange(start: .zero, duration: track.duration),
            trackID: track.trackID,
            preferredTransform: track.preferredTransform,
            colorSpace: track.colorSpace,
            recipe: recipe
        )]
        return AVVideoComposition(configuration: configuration)
    }

    /// The frame that stands for an edited video in the grid and the loupe before it plays:
    /// the first frame of its trimmed range, drawn through its edit, at most `longEdge`
    /// pixels on its long edge, in SDR as Otos shows stills.
    static func poster(of url: URL, recipe: EditRecipe, longEdge: Int) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = try await make(for: asset, recipe: recipe)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: longEdge, height: longEdge)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(seconds: recipe.trimStart ?? 0, preferredTimescale: 600)
        return try await generator.image(at: time).image
    }

    /// The track's frame as displayed: its natural size through its preferred transform.
    static func uprightSize(naturalSize: CGSize, preferredTransform: CGAffineTransform) -> CGSize {
        let size = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform).size
        return CGSize(width: abs(size.width), height: abs(size.height))
    }

    /// The edited video's size: the recipe's geometry applied to the upright frame, rounded
    /// to even pixels, which every video encoder takes.
    static func renderSize(of recipe: EditRecipe, upright: CGSize) -> CGSize {
        let edited = ImageRenderer.applyingGeometry(
            recipe, CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: upright))
        ).extent.size
        func even(_ value: CGFloat) -> CGFloat {
            max(2, (value / 2).rounded() * 2)
        }
        return CGSize(width: even(edited.width), height: even(edited.height))
    }

    enum CompositionError: Error, Equatable {
        case noVideoTrack
    }
}

/// What composing a video's edit needs to know of its video track, read once.
nonisolated struct VideoTrackFacts: Equatable, Sendable {
    let trackID: CMPersistentTrackID
    let naturalSize: CGSize
    let preferredTransform: CGAffineTransform
    let duration: CMTime
    /// The shortest time between two frames, so a composition never drops one.
    let frameDuration: CMTime
    let colorPrimaries: String?
    let colorTransferFunction: String?
    let colorYCbCrMatrix: String?

    var uprightSize: CGSize {
        VideoEditComposition.uprightSize(naturalSize: naturalSize, preferredTransform: preferredTransform)
    }

    /// The color space the track's tags name, which its composed frames are written in;
    /// Rec. 709, what an untagged video is shown as, when it names none.
    var colorSpace: CGColorSpace {
        var attachments: [CFString: Any] = [:]
        attachments[kCVImageBufferColorPrimariesKey] = colorPrimaries
        attachments[kCVImageBufferTransferFunctionKey] = colorTransferFunction
        attachments[kCVImageBufferYCbCrMatrixKey] = colorYCbCrMatrix
        if let space = CVImageBufferCreateColorSpaceFromAttachments(attachments as CFDictionary)?.takeRetainedValue() {
            return space
        }
        return CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    }

    static func read(_ asset: AVAsset) async throws -> VideoTrackFacts {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoEditComposition.CompositionError.noVideoTrack
        }
        let (naturalSize, transform, minFrame, rate, formats) = try await track.load(
            .naturalSize, .preferredTransform, .minFrameDuration, .nominalFrameRate, .formatDescriptions
        )
        let duration = try await asset.load(.duration)
        let frameDuration = minFrame.isNumeric && minFrame > .zero
            ? minFrame
            : CMTime(value: 1, timescale: CMTimeScale(max(1, rate.rounded())))
        func colorExtension(_ key: CFString) -> String? {
            formats.first.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) as? String }
        }
        return VideoTrackFacts(
            trackID: track.trackID,
            naturalSize: naturalSize,
            preferredTransform: transform,
            duration: duration,
            frameDuration: frameDuration,
            colorPrimaries: colorExtension(kCMFormatDescriptionExtension_ColorPrimaries),
            colorTransferFunction: colorExtension(kCMFormatDescriptionExtension_TransferFunction),
            colorYCbCrMatrix: colorExtension(kCMFormatDescriptionExtension_YCbCrMatrix)
        )
    }
}

/// One edit over the whole video: what `VideoEditCompositor` draws each frame with.
final nonisolated class VideoEditInstruction: NSObject, AVVideoCompositionInstructionProtocol, Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = false
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let trackID: CMPersistentTrackID
    let preferredTransform: CGAffineTransform
    /// The space composed frames are written in when the output buffer names none.
    let colorSpace: CGColorSpace
    let recipe: EditRecipe

    init(
        timeRange: CMTimeRange,
        trackID: CMPersistentTrackID,
        preferredTransform: CGAffineTransform,
        colorSpace: CGColorSpace,
        recipe: EditRecipe
    ) {
        self.timeRange = timeRange
        self.trackID = trackID
        self.preferredTransform = preferredTransform
        self.colorSpace = colorSpace
        self.recipe = recipe
    }

    /// Made on each ask: `NSValue` is not `Sendable`, so the instruction holds the ID itself.
    var requiredSourceTrackIDs: [NSValue]? {
        [NSNumber(value: trackID)]
    }
}

/// Draws each frame of a video with its instruction's recipe. AVFoundation makes it and
/// calls it from its own threads, several frames at once; it holds only a `CIContext`,
/// which is safe to share across them.
final nonisolated class VideoEditCompositor: NSObject, AVVideoCompositing, Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])

    /// Half-float RGBA keeps an HDR source's values above 1 through the filters; 10-bit
    /// and 8-bit YCbCr are what decoders hand over without a conversion.
    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [
            kCVPixelFormatType_64RGBAHalf,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_32BGRA,
        ],
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_64RGBAHalf, kCVPixelFormatType_32BGRA],
    ]
    let supportsWideColorSourceFrames = true
    let supportsHDRSourceFrames = true

    func renderContextChanged(_: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? VideoEditInstruction,
              let source = request.sourceFrame(byTrackID: instruction.trackID),
              let output = request.renderContext.newPixelBuffer()
        else {
            OtosLog.rendering.errorOperation("video.compose", phase: "noFrame", fields: [
                "time": "\(request.compositionTime.seconds)",
            ])
            request.finish(with: VideoEditComposition.CompositionError.noVideoTrack)
            return
        }
        let size = request.renderContext.size
        var image = CIImage(cvPixelBuffer: source).transformed(by: instruction.preferredTransform)
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        image = ImageRenderer.applyingRecipe(instruction.recipe, image)
        // The geometry's size is rounded to even pixels for the encoder: fit the frame to it.
        let extent = image.extent
        if extent.width > 0, extent.height > 0, extent.size != size {
            image = image
                .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                .transformed(by: CGAffineTransform(scaleX: size.width / extent.width, y: size.height / extent.height))
        }
        let colorSpace = CVImageBufferGetColorSpace(output)?.takeUnretainedValue() ?? instruction.colorSpace
        context.render(image, to: output, bounds: CGRect(origin: .zero, size: size), colorSpace: colorSpace)
        request.finish(withComposedVideoFrame: output)
    }
}
