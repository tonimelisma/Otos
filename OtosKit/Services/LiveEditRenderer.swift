import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import MediaMetadata
import OSLog
import UniformTypeIdentifiers

/// Live edit renderer guide
///
/// Renders the photo being edited each time a control moves (ADR 0036). The first render
/// of a photo opens it — a `CIRAWFilter` for a RAW, a decoded image otherwise — and keeps
/// it, with one `CIContext` that caches intermediates, for every later render of the
/// same photo. That reuse is what keeps a slider change in tens of milliseconds instead
/// of the second a fresh development takes (research 2026-10-24: 20–180 ms after the
/// first render).
///
/// An actor whose executor is its own serial queue: development is blocking CPU and GPU
/// work, and it runs on that queue rather than on a shared executor (ADR 0032 rule 6).
/// Its state — the open photo and the context — is not `Sendable` and never leaves it.
/// Each call that develops is counted while it runs (`DevelopCensus`: `edit` for the pane's
/// renderer, `defaultAuto` for enrichment's reader), so a render lane's develop logs it beside.
///
/// Renders are at the stored preview's size, so the image shown while dragging is the
/// one the photo's preview will be once the edit is saved, and `RenderedEditImages`
/// stages exactly that for the store. The caller has already made the original local.
/// A saved recipe's render: the image the pane shows, and the preview and thumbnail
/// staged from it for the store to promote.
nonisolated struct RenderedEditImages: Sendable {
    let image: DisplayImage
    let preview: StagedDerivedImage
    let thumbnail: StagedDerivedImage

    /// The label of the queue a save's encode runs on.
    static let stagingQueueLabel = "net.melisma.Otos.edit.staging"

    /// Encodes and writes the preview and thumbnail of `image`. Encoding is not rendering:
    /// it never runs on the renderer's queue, so a save's encode does not hold up the next
    /// live render. It blocks its thread inside Image I/O and VideoToolbox for the whole
    /// encode, so it runs on a queue of its own, never on the cooperative pool: on a
    /// three-core machine two saves' encodes and an Auto read held every pool thread, and
    /// every other task in the process waited (issue #47).
    @concurrent
    static func staging(_ image: DisplayImage, id: MediaAssetID, directory: URL) async throws -> RenderedEditImages {
        let queue = DispatchQueue(label: stagingQueueLabel, qos: .userInitiated)
        return try await withTaskExecutorPreference(queue) {
            try stage(image, id: id, directory: directory)
        }
    }

    private static func stage(_ image: DisplayImage, id: MediaAssetID, directory: URL) throws -> RenderedEditImages {
        OtosLog.rendering.noticeOperation("render.editProducts", phase: "staging", fields: [
            "id": id.relativePath.rawValue, "directory": directory.path(percentEncoded: false),
            "queue": String(cString: __dispatch_queue_get_label(nil)),
        ])
        let preview = try ThumbnailStore.stagePreview(
            image.cgImage, gain: image.gain, finalRelativeName: ThumbnailStore.previewRelativeName(for: id), in: directory
        )
        do {
            let thumbnail = try ThumbnailStore.stage(
                ThumbnailStore.scaled(image.cgImage, toLongEdge: ThumbnailStore.maxPixelSize),
                finalRelativeName: ThumbnailStore.relativeName(for: id),
                in: directory
            )
            return RenderedEditImages(image: image, preview: preview, thumbnail: thumbnail)
        } catch {
            ThumbnailStore.discard(preview, in: directory)
            throw error
        }
    }
}

actor LiveEditRenderer {
    private enum Source {
        case raw(CIRAWFilter)
        /// A decoded still, the long edge it was decoded at, and the gain an HDR file has (ADR 0087).
        case image(CIImage, decodedLongEdge: Int, gain: GainMap?)
        /// A video's frame at `seconds`, upright and as recorded — a log clip's converted, as
        /// the player draws it, by the source override it was decoded with (ADR 0071) — decoded once
        /// at the preview's size: the histogram, the white balance picker and the crop tool
        /// read it as they read a still.
        case frame(CIImage, seconds: Double, sourceChoice: VideoSourceChoice?)
    }

    private struct OpenPhoto {
        let url: URL
        /// The original's bytes, read once when the photo opens; a re-decode or a fresh
        /// RAW filter develops from them rather than reading the file again. Nil for a
        /// video, whose frames are decoded by AVFoundation.
        let still: ImageRenderer.StillSource?
        var source: Source
        /// The original's oriented full-resolution size.
        let nativeSize: CGSize
        /// A RAW's second filter, which keeps its highlights above white for the gain map. Its
        /// own, because `CIRAWFilter` develops again from the sensor when the range it is asked
        /// for changes, about 0.7 s, and answers at once while it stays: with one filter for each
        /// range, a control that moves develops neither again.
        var extended: CIRAWFilter?
        var facts: EditPhotoFacts
    }

    private let queue: DispatchSerialQueue
    /// Made on first use, on the edit queue: the renderer is built on the main actor at
    /// launch, and a Core Image context costs tens of milliseconds to make (2026-11-11).
    private lazy var context = CIContext(options: [.cacheIntermediates: true])
    private var open: OpenPhoto?

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// The name its develops are counted under (`DevelopCensus`): the edit pane's, or
    /// enrichment's default Auto reader's.
    private let censusKind: DevelopCensus.Kind
    /// How deep the calls counting a develop are, so a call inside another counts once.
    private var censusDepth = 0

    /// The Edit pane's renderer, on a queue of its own at the user's priority.
    init() {
        self.init(label: "net.melisma.Otos.render.edit", qos: .userInitiated, census: .edit)
    }

    private init(label: String, qos: DispatchQoS, census: DevelopCensus.Kind) {
        queue = DispatchSerialQueue(label: label, qos: qos)
        censusKind = census
    }

    /// Runs `body`, which develops the open photo, counted as one develop of this renderer.
    private func counted<T>(_ body: () throws -> T) rethrows -> T {
        guard censusDepth == 0 else { return try body() }
        censusDepth += 1
        defer { censusDepth -= 1 }
        return try DevelopCensus.during(censusKind, body)
    }

    /// Enrichment's reader of Auto applied by default (ADR 0075): the Edit pane's own reading, on
    /// a queue of its own at enrichment's priority, one photo at a time.
    static let defaultAuto = LiveEditRenderer(label: "net.melisma.Otos.render.auto", qos: .utility, census: .defaultAuto)

    /// Auto for the RAW at `url` as shot, as Apply Auto writes it by default (ADR 0075): the photo
    /// is opened, read exactly as the Edit pane's Auto reads it with no edit
    /// (`autoAdjustment(_:recipe:)`), and let go, all in one turn of this actor, so no other read
    /// opens another photo in between.
    func defaultAutoReading(_ url: URL) throws -> AutoAdjustmentReading {
        try counted {
            defer { close() }
            _ = try open(url)
            guard let reading = try autoAdjustment(url, recipe: .neutral) else {
                throw ImageRenderer.RenderError.unreadable
            }
            return reading
        }
    }

    /// Opens the photo at `url`, if it is not the one open, and reports its facts and
    /// upright size.
    func open(_ url: URL) throws -> OpenedEditPhoto {
        try counted {
            let photo = try openPhoto(url)
            return OpenedEditPhoto(facts: photo.facts, pixelSize: photo.nativeSize)
        }
    }

    /// Opens the video at `url` at its frame `seconds` in, if that is not the frame open, and
    /// reports its facts and upright size. The frame is decoded at the preview's size, in
    /// SDR as Otos shows stills; the video itself plays through its composition.
    func openVideoFrame(_ url: URL, at seconds: Double, sourceChoice: VideoSourceChoice? = nil) async throws -> OpenedEditPhoto {
        if let open, open.url == url, case let .frame(_, openSeconds, openChoice) = open.source,
           openSeconds == seconds, openChoice == sourceChoice
        {
            return OpenedEditPhoto(facts: open.facts, pixelSize: open.nativeSize)
        }
        context.clearCaches()
        let asset = AVURLAsset(url: url)
        let track = try await VideoTrackFacts.read(asset)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // The edit acts on a log clip's converted picture: its neutral composition is the
        // conversion alone, and nil for any other clip.
        generator.videoComposition = VideoEditComposition.make(for: track, recipe: EditRecipe(source: sourceChoice))
        let longEdge = ThumbnailStore.previewMaxPixelSize
        generator.maximumSize = CGSize(width: longEdge, height: longEdge)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        let photo = OpenPhoto(
            url: url,
            still: nil,
            source: .frame(CIImage(cgImage: frame), seconds: seconds, sourceChoice: sourceChoice),
            nativeSize: track.uprightSize,
            facts: .video(source: track.detectedSource)
        )
        open = photo
        return OpenedEditPhoto(facts: photo.facts, pixelSize: photo.nativeSize)
    }

    /// The photo at `url` with `recipe` applied, at the preview's size, as a pane shows it.
    func render(_ url: URL, recipe: EditRecipe) throws -> DisplayImage {
        let start = ContinuousClock.now
        let rendered = try counted { () throws -> DisplayImage? in
            guard let picture = try DisplayImage.rendered(developed(url, recipe: recipe), context: context) else { return nil }
            return picture.lit(by: gain(url, recipe: recipe, picture: picture.cgImage), context: context)
        }
        guard let image = rendered else {
            throw ImageRenderer.RenderError.renderFailed
        }
        // The size is logged because the scale factor decides it, and a wrong one costs a
        // fresh development (research 2026-10-26-live-edit-latency).
        OtosLog.rendering.debugOperation("render.liveEdit", phase: "finish", fields: [
            "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
            "width": "\(image.width)", "height": "\(image.height)",
            "path": url.path(percentEncoded: false),
        ])
        return image
    }

    /// The gain of `picture`, the photo at `url` just rendered with `recipe`, as `ImageRenderer`
    /// makes it for the stored preview: a RAW's by the look, from its second filter; an HDR
    /// file's its own, moved with the photo; nil for a photo that is SDR, or a video's frame.
    private func gain(_ url: URL, recipe: EditRecipe, picture: CGImage) -> GainMap? {
        guard var photo = open, photo.url == url else { return nil }
        switch photo.source {
        case .frame:
            return nil
        case let .image(decoded, _, gain):
            return ImageRenderer.editedGain(gain, of: decoded.extent.size, recipe: recipe, edited: picture)
        case let .raw(filter):
            return ImageRenderer.gain("live") {
                if recipe.auto == .vivid {
                    return try ImageRenderer.vividGain(
                        sdr: picture, finished: developed(url, recipe: recipe), recipe: recipe, context: context
                    )
                }
                guard let still = photo.still else { throw ImageRenderer.RenderError.unreadable }
                let extended: CIRAWFilter
                if let opened = photo.extended {
                    extended = opened
                } else {
                    extended = try ImageRenderer.openRAW(still, outputLongEdge: nil, recipe: .neutral).filter
                    photo.extended = extended
                    open = photo
                }
                extended.scaleFactor = filter.scaleFactor
                let image = try ImageRenderer.developed(
                    extended, recipe: Self.resolved(recipe, facts: photo.facts), extendedRange: HDRLook.extendedRangeAmount
                )
                return try ImageRenderer.developedGain(
                    sdr: picture,
                    extended: ImageRenderer.applyingEffects(recipe, ImageRenderer.applyingGeometry(recipe, image)),
                    context: context
                )
            }
        }
    }

    /// The white balance that makes the photo neutral at `point` of the photo as it is
    /// shown — edited with `shown`'s geometry — given as a fraction of its width and height
    /// from the top-left corner. The point is mapped back through that geometry to the
    /// developed photo (`EditGeometry`), so a turned, straightened or cropped photo picks
    /// the pixel under the click.
    ///
    /// A RAW asks its pipeline (`CIRAWFilter.neutralLocation`, which takes a point in the
    /// oriented, scaled output with a bottom-left origin; measured 2026-10-25). Any other
    /// still samples the original's color there and solves for the relative temperature
    /// and tint that make it gray.
    func neutralWhiteBalance(
        _ url: URL,
        at point: CGPoint,
        shown: EditRecipe
    ) throws -> (temperature: Double, tint: Double) {
        // Counted whole: the image `developedImage` returns is lazy, and the pixels are read
        // when the neutral is solved or sampled below.
        try counted {
            let developed = try developedImage(url, recipe: shown)
            let geometry = EditGeometry(recipe: shown, developedSize: developed.extent.size)
            let location = geometry.developedPoint(atEditedFraction: point)
            guard let photo = open else {
                throw ImageRenderer.RenderError.renderFailed
            }
            switch photo.source {
            case let .raw(filter):
                filter.neutralLocation = CGPoint(
                    x: developed.extent.minX + location.x,
                    y: developed.extent.minY + location.y
                )
                return (Double(filter.neutralTemperature), Double(filter.neutralTint))
            case let .image(image, _, _), let .frame(image, _, _):
                let sample = try sampledColor(image, at: location)
                return try relativeWhiteBalanceNeutralizing(sample)
            }
        }
    }

    /// The photo developed with `recipe` at the size it is already developed at, as Auto crop
    /// and Auto straighten read it (ADR 0045): the frame as saved, or the unedited photo.
    ///
    /// Nil when `url` is no longer the open photo. A read for a photo the user has left never
    /// reopens it: that would develop it again, a second for a RAW, and push out the photo
    /// being edited, which its next render would then develop again too.
    func analysisImage(_ url: URL, recipe: EditRecipe) throws -> CGImage? {
        guard open?.url == url else { return nil }
        return try counted { try ImageRenderer.bitmap(developed(url, recipe: recipe), context: context) }
    }

    /// Auto (ADR 0066) for the open photo as `recipe` frames it: `recipe`'s geometry with every
    /// adjustment set, fitted to Apple's Auto of the frame (`AutoAdjustmentFit`).
    ///
    /// Nil when `url` is no longer the open photo, as `analysisImage`. Apple reads the frame
    /// developed with no adjustment at the preview's size, scaled to its analysis size; a RAW is
    /// then developed again at the fit's size for each exposure and white balance the fit tries,
    /// on this queue, which owns its filter. The fit renders with a context of its own that keeps
    /// no intermediates: its candidates are each rendered once.
    func autoAdjustment(_ url: URL, recipe: EditRecipe) throws -> AutoAdjustmentReading? {
        try counted { try readAuto(url, recipe: recipe) }
    }

    private func readAuto(_ url: URL, recipe: EditRecipe) throws -> AutoAdjustmentReading? {
        guard open?.url == url else { return nil }
        let start = ContinuousClock.now
        let base = recipe.autoBase
        let fit = AutoAdjustmentFit(context: autoContext)
        let frame = try ImageRenderer.applyingGeometry(base, developedImage(url, recipe: base))
        let apple = AppleAuto(reading: fit.cached(fit.scaled(frame, to: AutoAdjustment.analysisLongEdge)))
        let analysed = ContinuousClock.now
        guard var photo = open else { return nil }
        var result: AutoAdjustmentResult
        switch photo.source {
        case .image:
            result = fit.fitStill(frame, apple: apple, base: base)
        case .frame:
            // A video's Auto reads 48 frames of its trimmed range (`VideoAutoAdjustment`),
            // never the one frame the pane holds.
            throw ImageRenderer.RenderError.unreadable
        case let .raw(opened):
            var filter = opened
            let native = photo.nativeSize
            let scale = Float(min(1, AutoAdjustment.fitLongEdge
                    / (max(native.width, native.height) * base.cropLongEdgeFraction(ofOriginal: native))))
            let expectedLongEdge = Double(scale) * max(native.width, native.height)
            let facts = photo.facts
            result = try fit.fitRAW(
                develop: { pipeline in
                    var developing = Self.resolved(base, facts: facts)
                    developing.exposure = pipeline.exposure
                    developing.temperature = pipeline.temperature
                    developing.tint = pipeline.tint
                    filter.scaleFactor = scale
                    var image = try ImageRenderer.developed(filter, recipe: developing)
                    // RAW9 can hand back a half-size image on a repeated read; a fresh filter
                    // reads correctly once (research 2026-10-24).
                    if max(image.extent.width, image.extent.height) < expectedLongEdge * 0.75 {
                        guard let still = photo.still else { throw ImageRenderer.RenderError.unreadable }
                        filter = try ImageRenderer.openRAW(still, outputLongEdge: nil, recipe: base).filter
                        filter.scaleFactor = scale
                        image = try ImageRenderer.developed(filter, recipe: developing)
                    }
                    return ImageRenderer.applyingGeometry(base, image)
                },
                asShotWhite: (facts.asShotTemperature ?? 5000, facts.asShotTint ?? 0),
                apple: apple,
                base: base
            )
            result.recipe.auto = .normal
            if filter !== opened {
                photo.source = .raw(filter)
                open = photo
            }
        }
        let reading = AutoAdjustmentReading(
            result: result,
            apple: apple,
            analysis: analysed - start,
            fit: ContinuousClock.now - analysed
        )
        OtosLog.rendering.noticeOperation("edit.auto", phase: "read", fields: reading.logFields.merging([
            "kind": photo.facts.isRAW ? "raw" : "still",
            "frame": "\(Int(frame.extent.width))x\(Int(frame.extent.height))",
            "path": url.path(percentEncoded: false),
        ]) { $1 })
        return reading
    }

    /// Made on first use, on the edit queue, for Auto's fits.
    private lazy var autoContext = CIContext(options: [.cacheIntermediates: false])

    /// Lets go of the open photo, when editing moves to another photo or ends.
    func close() {
        open = nil
        context.clearCaches()
    }

    private func developed(_ url: URL, recipe: EditRecipe) throws -> CIImage {
        try ImageRenderer.applyingEffects(recipe, ImageRenderer.applyingGeometry(recipe, developedImage(url, recipe: recipe)))
    }

    /// The open photo developed with `recipe`'s adjustments but not its geometry, at the
    /// size `recipe`'s crop needs for its edited long edge to reach the preview's.
    private func developedImage(_ url: URL, recipe: EditRecipe) throws -> CIImage {
        var photo = try openPhoto(url)
        let previewLongEdge = ThumbnailStore.previewMaxPixelSize
        switch photo.source {
        case let .frame(image, _, _):
            return ImageRenderer.applying(recipe, toDevelopedRAW: false, image)
        case let .image(image, decodedLongEdge, _):
            guard let still = photo.still else {
                throw ImageRenderer.RenderError.unreadable
            }
            let nativeLongEdge = Int(max(photo.nativeSize.width, photo.nativeSize.height))
            let fraction = recipe.cropLongEdgeFraction(ofOriginal: photo.nativeSize)
            let needed = min(nativeLongEdge, Int((Double(previewLongEdge) / fraction).rounded(.up)))
            guard abs(needed - decodedLongEdge) > 1 else {
                return ImageRenderer.applying(recipe, toDevelopedRAW: false, image)
            }
            // A crop changed how much of the frame is kept: decode again at the size it needs.
            let decoded = try ImageRenderer.decodeImage(still, outputLongEdge: previewLongEdge, recipe: recipe)
            let redecoded = CIImage(cgImage: decoded.image)
            photo.source = .image(
                redecoded, decodedLongEdge: max(decoded.image.width, decoded.image.height), gain: decoded.gain
            )
            open = photo
            context.clearCaches()
            return ImageRenderer.applying(recipe, toDevelopedRAW: false, redecoded)
        case let .raw(filter):
            let resolved = Self.resolved(recipe, facts: photo.facts)
            let scale = ImageRenderer.rawScaleFactor(
                nativeSize: photo.nativeSize, outputLongEdge: previewLongEdge, recipe: recipe
            )
            filter.scaleFactor = scale
            let expectedLongEdge = Double(scale) * Double(max(photo.nativeSize.width, photo.nativeSize.height))
            let image = try ImageRenderer.developed(filter, recipe: resolved)
            // RAW9 can hand back a half-size image on a repeated read; a fresh filter reads
            // correctly once (research 2026-10-24).
            guard max(image.extent.width, image.extent.height) < expectedLongEdge * 0.75 else {
                return image
            }
            guard let still = photo.still else {
                throw ImageRenderer.RenderError.unreadable
            }
            let fresh = try ImageRenderer.openRAW(still, outputLongEdge: previewLongEdge, recipe: recipe).filter
            photo.source = .raw(fresh)
            open = photo
            return try ImageRenderer.developed(fresh, recipe: resolved)
        }
    }

    /// `recipe` with every value a RAW's pipeline takes made explicit: the open filter keeps
    /// whatever the last render set, so as shot and the decoder's own amounts are set back
    /// explicitly rather than left to the filter's state.
    private static func resolved(_ recipe: EditRecipe, facts: EditPhotoFacts) -> EditRecipe {
        var resolved = recipe
        resolved.temperature = recipe.temperature ?? facts.asShotTemperature
        resolved.tint = recipe.tint ?? facts.asShotTint
        resolved.sharpening = recipe.sharpening ?? facts.rawDetail[.sharpening]
        resolved.noiseReduction = recipe.noiseReduction ?? facts.rawDetail[.noiseReduction]
        resolved.colorNoiseReduction = recipe.colorNoiseReduction ?? facts.rawDetail[.colorNoiseReduction]
        resolved.detail = recipe.detail ?? facts.rawDetail[.detail]
        resolved.moireReduction = recipe.moireReduction ?? facts.rawDetail[.moireReduction]
        resolved.lensCorrection = recipe.lensCorrection ?? facts.lensCorrectionDefault
        return resolved
    }

    private func openPhoto(_ url: URL) throws -> OpenPhoto {
        if let open, open.url == url {
            return open
        }
        // A video opens at a frame (`openVideoFrame`), never by reading its bytes as a still.
        guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) != true else {
            throw ImageRenderer.RenderError.unreadable
        }
        context.clearCaches()
        let longEdge = ThumbnailStore.previewMaxPixelSize
        let still = try ImageRenderer.StillSource.read(url)
        var photo: OpenPhoto
        if ImageRenderer.isRAW(url) {
            let opened = try ImageRenderer.openRAW(still, outputLongEdge: longEdge, recipe: .neutral)
            photo = OpenPhoto(
                url: url,
                still: still,
                source: .raw(opened.filter),
                nativeSize: opened.nativeSize,
                facts: Self.rawFacts(opened.filter)
            )
        } else {
            let decoded = try ImageRenderer.decodeImage(still, outputLongEdge: longEdge, recipe: .neutral)
            photo = OpenPhoto(
                url: url,
                still: still,
                source: .image(
                    CIImage(cgImage: decoded.image),
                    decodedLongEdge: max(decoded.image.width, decoded.image.height),
                    gain: decoded.gain
                ),
                nativeSize: decoded.nativePixelSize,
                facts: .still
            )
        }
        photo.facts.cameraLevel = MediaMetadataReader.read(url: url).levelingTurnDegrees
        open = photo
        return photo
    }

    /// What a just-opened RAW's filter says before any recipe touches it: its as-shot white
    /// balance, the Detail amounts its decoder supports, and its lens correction default.
    private static func rawFacts(_ filter: CIRAWFilter) -> EditPhotoFacts {
        var detail: [EditControl: Double] = [:]
        if filter.isSharpnessSupported {
            detail[.sharpening] = Double(filter.sharpnessAmount) * 100
        }
        if filter.isLuminanceNoiseReductionSupported {
            detail[.noiseReduction] = Double(filter.luminanceNoiseReductionAmount) * 100
        }
        if filter.isColorNoiseReductionSupported {
            detail[.colorNoiseReduction] = Double(filter.colorNoiseReductionAmount) * 100
        }
        if filter.isDetailSupported {
            detail[.detail] = Double(filter.detailAmount) / 3 * 100
        }
        if filter.isMoireReductionSupported {
            detail[.moireReduction] = Double(filter.moireReductionAmount) * 100
        }
        return EditPhotoFacts(
            isRAW: true,
            asShotTemperature: Double(filter.neutralTemperature),
            asShotTint: Double(filter.neutralTint),
            rawDetail: detail,
            lensCorrectionDefault: filter.isLensCorrectionSupported ? filter.isLensCorrectionEnabled : nil
        )
    }

    /// The mean color of a 5-pixel square around `point` (the image's own coordinates,
    /// y up), as the one-pixel image `CIAreaAverage` produces.
    private func sampledColor(_ image: CIImage, at point: CGPoint) throws -> CIImage {
        let extent = image.extent
        let center = CGPoint(x: extent.minX + point.x, y: extent.minY + point.y)
        let area = CIFilter.areaAverage()
        area.inputImage = image
        area.extent = CGRect(x: center.x - 2, y: center.y - 2, width: 5, height: 5).intersection(extent)
        guard let average = area.outputImage else {
            throw ImageRenderer.RenderError.renderFailed
        }
        return average
    }

    /// Solves, by Newton steps with a numeric Jacobian, for the relative temperature and
    /// tint under which the one-pixel `swatch` renders gray. Each step renders three
    /// one-pixel images; five steps converge for any cast inside the sliders' range. The
    /// answer is clamped to that range, so a cast stronger than it can correct goes as far
    /// as the sliders go.
    private func relativeWhiteBalanceNeutralizing(_ swatch: CIImage) throws -> (temperature: Double, tint: Double) {
        func cast(_ temperature: Double, _ tint: Double) throws -> (Double, Double) {
            let rgb = try pixel(ImageRenderer.relativeWhiteBalance(temperature: temperature, tint: tint, swatch))
            // A black point has no cast to measure; the pick fails rather than reading as gray.
            guard rgb.green > 0 else { throw ImageRenderer.RenderError.renderFailed }
            return (rgb.red / rgb.green - 1, rgb.blue / rgb.green - 1)
        }
        var temperature = 0.0
        var tint = 0.0
        let delta = 1.0
        for _ in 0 ..< 5 {
            let base = try cast(temperature, tint)
            let byTemperature = try cast(temperature + delta, tint)
            let byTint = try cast(temperature, tint + delta)
            // Jacobian of (red cast, blue cast) by (temperature, tint).
            let redByTemperature = (byTemperature.0 - base.0) / delta
            let redByTint = (byTint.0 - base.0) / delta
            let blueByTemperature = (byTemperature.1 - base.1) / delta
            let blueByTint = (byTint.1 - base.1) / delta
            let determinant = redByTemperature * blueByTint - redByTint * blueByTemperature
            guard abs(determinant) > 1e-12 else { break }
            temperature -= (blueByTint * base.0 - redByTint * base.1) / determinant
            tint -= (redByTemperature * base.1 - blueByTemperature * base.0) / determinant
            temperature = min(max(temperature, -100), 100)
            tint = min(max(tint, -100), 100)
        }
        return (temperature.rounded(), tint.rounded())
    }

    private struct LinearRGB {
        let red: Double
        let green: Double
        let blue: Double
    }

    private func pixel(_ image: CIImage) throws -> LinearRGB {
        var rgba = [Float](repeating: 0, count: 4)
        context.render(
            image,
            toBitmap: &rgba,
            rowBytes: 16,
            bounds: CGRect(x: image.extent.minX, y: image.extent.minY, width: 1, height: 1),
            format: .RGBAf,
            colorSpace: Self.linearSRGB
        )
        guard rgba[0].isFinite, rgba[1].isFinite, rgba[2].isFinite else {
            throw ImageRenderer.RenderError.renderFailed
        }
        return LinearRGB(red: Double(rgba[0]), green: Double(rgba[1]), blue: Double(rgba[2]))
    }

    private static let linearSRGB = CGColorSpace(name: CGColorSpace.linearSRGB) ?? CGColorSpaceCreateDeviceRGB()
}
