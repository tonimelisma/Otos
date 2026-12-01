import AVFoundation
import CoreImage
import Foundation
import MediaMetadata
import OSLog

/// Video edit composition guide
///
/// A video's edit (ADR 0036) is applied to its frames by one `AVVideoComposition`, made
/// here and handed to whatever draws or writes the video: the loupe's player item, an
/// `AVAssetImageGenerator` for a poster frame, `VideoEncoder`'s reader for an export or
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
/// source"). A camera log clip is the exception: its frames are converted to HLG BT.2020
/// first (`LogConversion`, ADR 0066), so the edit acts on the converted picture and the
/// composition is HLG. A recipe that changes no pixel — neutral, or only a trim — on a clip
/// that is not log needs no composition, and `make` returns nil: the video is drawn as
/// recorded.
nonisolated enum VideoEditComposition {
    /// The composition that draws `asset` with `recipe` under Settings' default look
    /// (`defaultLook`, ADR 0074), or nil when it changes no pixel: no edit of the pixels, a clip
    /// that is not log and no default look. Throws when the asset's video track cannot be read.
    static func make(
        for asset: AVURLAsset, recipe: EditRecipe, defaultLook: Bool, rule: CameraExposure.Rule? = CameraExposure.chosenRule
    ) async throws -> AVVideoComposition? {
        let track = try await VideoTrackFacts.read(asset)
        let plan = try await plan(url: asset.url, track: track, recipe: recipe, defaultLook: defaultLook, rule: rule)
        return make(for: track, recipe: recipe, plan: plan)
    }

    /// The default look's plan for drawing the clip at `url` with `recipe` under Settings'
    /// `defaultLook` (ADR 0074): nil unless the look is on for it — Settings' choice or the
    /// recipe's own — its source is a camera's neutral HLG or log, and an exposure rule is chosen
    /// (`CameraExposure.chosenRule`). Made once per clip, source and rule (`CameraRenderingPlans`).
    static func plan(
        url: URL, track: VideoTrackFacts, recipe: EditRecipe, defaultLook: Bool,
        rule: CameraExposure.Rule? = CameraExposure.chosenRule
    ) async throws -> CameraRenderingPlan? {
        let source = track.source(recipe.source)
        guard let rule, DefaultLook.isOn(recipe, setting: defaultLook), DefaultLook.rendersCamera(source) else {
            return nil
        }
        return try await CameraRenderingPlans.shared.plan(url: url, track: track, source: source, rule: rule)
    }

    /// The composition for a video whose track facts are already read: built at once, so a
    /// player can take a new one for every change of the edit. `plan` is the default look's for
    /// the recipe's source, nil when the clip is drawn without one.
    static func make(for track: VideoTrackFacts, recipe: EditRecipe, plan: CameraRenderingPlan?) -> AVVideoComposition? {
        let conversion = LogConversion(track.source(recipe.source))
        guard recipe.editsPixels || conversion != nil || plan != nil else {
            return nil
        }
        var configuration = AVVideoComposition.Configuration()
        configuration.customVideoCompositorClass = VideoEditCompositor.self
        configuration.frameDuration = track.frameDuration
        configuration.renderSize = renderSize(of: recipe, upright: track.uprightSize)
        if conversion != nil || plan != nil {
            configuration.colorPrimaries = AVVideoColorPrimaries_ITU_R_2020
            configuration.colorTransferFunction = AVVideoTransferFunction_ITU_R_2100_HLG
            configuration.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_2020
        } else {
            configuration.colorPrimaries = track.colorPrimaries
            configuration.colorTransferFunction = track.colorTransferFunction
            configuration.colorYCbCrMatrix = track.colorYCbCrMatrix
        }
        configuration.sourceTrackIDForFrameTiming = track.trackID
        configuration.instructions = [VideoEditInstruction(
            timeRange: CMTimeRange(start: .zero, duration: track.duration),
            trackID: track.trackID,
            preferredTransform: track.preferredTransform,
            colorSpace: conversion != nil || plan != nil ? Self.hlgSpace : track.colorSpace,
            recipe: recipe,
            logConversion: conversion,
            cameraRendering: plan,
            fullRange: track.fullRange
        )]
        return AVVideoComposition(configuration: configuration)
    }

    /// BT.2100 HLG, what a converted log clip's frames are written in.
    static let hlgSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? CGColorSpaceCreateDeviceRGB()

    /// The frame that stands for a composed video in the grid and the loupe before it plays,
    /// drawn through its composition, at most `longEdge` pixels on its long edge, in SDR as
    /// Otos shows stills; nil when nothing composes it (its recorded frame is QuickLook's).
    /// An edited video's is the first frame of its trimmed range; a log clip whose recipe
    /// changes no pixel shows its first frame, because a trim alone keeps a video's products
    /// current (`CatalogStore.videoProductsStayCurrent`).
    static func poster(
        of url: URL, recipe: EditRecipe, defaultLook: Bool, longEdge: Int, rule: CameraExposure.Rule? = CameraExposure.chosenRule
    ) async throws -> CGImage? {
        let asset = AVURLAsset(url: url)
        guard let composition = try await make(for: asset, recipe: recipe, defaultLook: defaultLook, rule: rule) else {
            return nil
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: longEdge, height: longEdge)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(seconds: recipe.editsPixels ? recipe.trimStart ?? 0 : 0, preferredTimescale: 600)
        return try await generator.image(at: time).image
    }

    /// The transform that stands a decoded frame of `storedSize` upright in Core Image, at
    /// the origin, as AVFoundation displays it. A track's `preferredTransform` is written in
    /// AVFoundation's space, whose origin is the top left; Core Image's is the bottom left.
    /// Applied directly, a quarter turn would come out the other way, and a phone clip held
    /// upright would be drawn upside down, so it is applied between two vertical flips:
    /// the stored frame's into AVFoundation's space, and the upright frame's back out.
    static func uprightTransform(storedSize: CGSize, preferredTransform: CGAffineTransform) -> CGAffineTransform {
        let upright = CGRect(origin: .zero, size: storedSize).applying(preferredTransform)
        let intoTopLeft = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: storedSize.height)
        let toOrigin = CGAffineTransform(translationX: -upright.minX, y: -upright.minY)
        let intoBottomLeft = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: upright.height)
        return intoTopLeft.concatenating(preferredTransform).concatenating(toOrigin).concatenating(intoBottomLeft)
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
    /// The stream's `FullRangeVideo`: whether its code values span 0…1023 rather than
    /// 64…940, which a log curve written on code values needs (`LogConversion`).
    let fullRange: Bool
    /// The camera log encoding the file records, as MediaMetadata reads it (ADR 0066); nil
    /// for a clip that records none, or one that is not a local file.
    let logEncoding: LogEncoding?
    /// The stream already carries Dolby Vision (`DolbyVisionExport.carriesDolbyVision`): the
    /// camera graded it for HDR display, as an iPhone does every HDR clip.
    var carriesDolbyVision = false
    /// The maker the file records (MediaMetadata's `Camera.make`); nil when it records none,
    /// or for an asset that is not a local file.
    var cameraMake: String?
    /// The camera's recorded exposure, EV100, the median over the frames that record it
    /// (MediaMetadata's `VideoExposure`, ENR-039); nil when it records none. What the default
    /// look's exposure reads (`CameraRenderingPlanner`).
    var exposureValue100: Double?

    /// What the source stage detects for the recording (ADR 0071).
    var detectedSource: VideoSource {
        VideoSource.detected(
            logEncoding: logEncoding, transferFunction: colorTransferFunction,
            carriesDolbyVision: carriesDolbyVision, cameraMake: cameraMake
        )
    }

    /// The recording's source with the recipe's override (`EditRecipe.source`).
    func source(_ choice: VideoSourceChoice?) -> VideoSource {
        detectedSource.overridden(by: choice)
    }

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

    /// Reads the track, and for a local file the log encoding and maker it records.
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
        let fullRange = formats.first.flatMap {
            CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool
        } ?? false
        let recorded = await recorded((asset as? AVURLAsset)?.url)
        return VideoTrackFacts(
            trackID: track.trackID,
            naturalSize: naturalSize,
            preferredTransform: transform,
            duration: duration,
            frameDuration: frameDuration,
            colorPrimaries: colorExtension(kCMFormatDescriptionExtension_ColorPrimaries),
            colorTransferFunction: colorExtension(kCMFormatDescriptionExtension_TransferFunction),
            colorYCbCrMatrix: colorExtension(kCMFormatDescriptionExtension_YCbCrMatrix),
            fullRange: fullRange,
            logEncoding: recorded.logEncoding,
            carriesDolbyVision: formats.first.map(DolbyVisionExport.carriesDolbyVision) ?? false,
            cameraMake: recorded.cameraMake,
            exposureValue100: recorded.exposureValue100
        )
    }
}

nonisolated extension VideoTrackFacts {
    /// The log encoding, the maker and the recorded exposure a local file records, as
    /// MediaMetadata reads them in one read; nil for any it records none of, and all for an
    /// asset that is not a local file. Off the caller's actor: the library reads the file's
    /// boxes synchronously.
    @concurrent
    static func recorded(_ url: URL?) async -> (logEncoding: LogEncoding?, cameraMake: String?, exposureValue100: Double?) {
        guard let url, url.isFileURL else {
            return (nil, nil, nil)
        }
        let result = MediaMetadataReader.read(url: url)
        return (result.video?.logEncoding, result.camera?.make, result.video?.exposure?.exposureValue100)
    }
}

/// One edit over the whole video: what `VideoEditCompositor` draws each frame with.
final nonisolated class VideoEditInstruction: NSObject, AVVideoCompositionInstructionProtocol, Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = false
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let trackID: CMPersistentTrackID
    /// The track's preferred transform, in AVFoundation's top-left-origin space; the
    /// compositor stands each frame upright with it through `uprightTransform`.
    let preferredTransform: CGAffineTransform
    /// The space composed frames are written in when the output buffer names none.
    let colorSpace: CGColorSpace
    let recipe: EditRecipe
    /// The conversion a log clip's frames go through before the recipe; nil for any other.
    let logConversion: LogConversion?
    /// The default look's stage the frames go through after any conversion and before the
    /// recipe (ADR 0074); nil when the clip is drawn without one.
    let cameraRendering: CameraRenderingPlan?
    /// The source's `FullRangeVideo`, which the conversion reads code values with.
    let fullRange: Bool

    init(
        timeRange: CMTimeRange,
        trackID: CMPersistentTrackID,
        preferredTransform: CGAffineTransform,
        colorSpace: CGColorSpace,
        recipe: EditRecipe,
        logConversion: LogConversion? = nil,
        cameraRendering: CameraRenderingPlan? = nil,
        fullRange: Bool = false
    ) {
        self.timeRange = timeRange
        self.trackID = trackID
        self.preferredTransform = preferredTransform
        self.colorSpace = colorSpace
        self.recipe = recipe
        self.logConversion = logConversion
        self.cameraRendering = cameraRendering
        self.fullRange = fullRange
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
        var image = CIImage(cvPixelBuffer: source)
        if let conversion = instruction.logConversion {
            do {
                image = try conversion.hlg(from: image, fullRange: instruction.fullRange)
            } catch {
                OtosLog.rendering.errorOperation("video.compose", phase: "logConversion", fields: [
                    "time": "\(request.compositionTime.seconds)", "error": String(describing: error),
                ])
                request.finish(with: error)
                return
            }
        }
        if let plan = instruction.cameraRendering {
            do {
                image = try CameraRendering.applied(plan, to: image)
            } catch {
                OtosLog.rendering.errorOperation("video.compose", phase: "cameraRendering", fields: [
                    "time": "\(request.compositionTime.seconds)", "error": String(describing: error),
                ])
                request.finish(with: error)
                return
            }
        }
        image = image.transformed(by: VideoEditComposition.uprightTransform(
            storedSize: image.extent.size, preferredTransform: instruction.preferredTransform
        ))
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
