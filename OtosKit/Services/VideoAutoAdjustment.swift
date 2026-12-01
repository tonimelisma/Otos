import AVFoundation
import CoreImage
import Foundation
import OSLog

/// Video Auto guide
///
/// Auto for a video (ADR 0068) reads 48 exact frames evenly spaced over the trimmed range: one
/// frame can be a passing moment (a flash, a pan into shadow), and 48 frames' per-parameter median
/// lands within a third of a just-noticeable step of the whole clip's, where one frame was off by
/// up to 22 (research 2026-11-29-auto). Frames are drawn through the video's own composition with
/// no adjustment — upright, turned, flipped and cropped as the recipe frames them, a camera log
/// clip converted to HLG (ADR 0066) — the picture the edit acts on.
///
/// A clip whose source is Finished (ADR 0071) — HDR carrying Dolby Vision, PQ, a phone's HDR, or
/// one the person marked so — is left as it is: Auto makes no tone change there.
///
/// A camera's neutral HDR clip, and a log clip drawn as HLG, gets camera Auto (`CameraAuto`,
/// ADR 0076): a plan from four of its frames by the scene key, turned into the sliders. An SDR
/// video is fitted as a photo is, to the median of Apple's Auto over 48 of its frames, on a mosaic
/// of nine of them, so one search covers the clip.
///
/// The caller has made the original local. Reading frames is asynchronous; profiling, Apple's
/// Auto (Vision) and fitting block their thread for seconds, so the whole read runs on a queue
/// of its own (`analysisQueueLabel`) and keeps its own context, never on the cooperative pool:
/// on a three-core machine such blocking calls held every pool thread and every other task in
/// the process waited (issue #47).
nonisolated enum VideoAutoAdjustment {
    static let sampledFrames = 48
    /// Frames laid in the fit's mosaic, and each one's long edge there.
    static let mosaicFrames = 9
    static let mosaicFrameLongEdge = 64.0
    /// The long edge frames are read at: Apple's analysis size.
    static let frameLongEdge = AutoAdjustment.analysisLongEdge

    /// The times sampled in a range: the middles of `count` equal slices of it.
    static func sampleTimes(from start: Double, to end: Double, count: Int = sampledFrames) -> [Double] {
        guard end > start, count > 0 else { return [start] }
        return (0 ..< count).map { start + (end - start) * (Double($0) + 0.5) / Double(count) }
    }

    /// Whether a transfer function is HDR: HLG or PQ.
    static func isHDR(transferFunction: String?) -> Bool {
        transferFunction == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
            || transferFunction == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
    }

    /// The label of the queue a video's analysis runs on.
    static let analysisQueueLabel = "net.melisma.Otos.auto.analysis"

    /// Auto for the video at `url` as `recipe` trims and frames it.
    @concurrent
    static func read(_ url: URL, recipe: EditRecipe) async throws -> AutoAdjustmentReading {
        let queue = DispatchQueue(label: analysisQueueLabel, qos: .userInitiated)
        return try await withTaskExecutorPreference(queue) {
            try await analyse(url, recipe: recipe)
        }
    }

    /// Auto as Settings' Apply Auto applies it to an unedited video (ADR 0076): camera Auto for a
    /// camera's neutral HDR or log clip, read as the Edit pane's Auto reads it with no edit, on a
    /// queue of its own at enrichment's priority; nil for any other video, which Auto is not
    /// applied to by default.
    @concurrent
    static func defaultAutoReading(_ url: URL) async throws -> AutoAdjustmentReading? {
        let queue = DispatchQueue(label: defaultAutoQueueLabel, qos: .utility)
        return try await withTaskExecutorPreference(queue) {
            let asset = AVURLAsset(url: url)
            let track = try await VideoTrackFacts.read(asset)
            guard takesCameraAuto(track.detectedSource, track: track) else {
                return nil
            }
            return try await analyse(url, recipe: .neutral, asset: asset, track: track)
        }
    }

    /// The label of the queue Apply Auto's video readings run on.
    static let defaultAutoQueueLabel = "net.melisma.Otos.auto.default.video"

    /// Whether a clip read as `source` gets camera Auto (ADR 0076): a camera's neutral HDR, or log
    /// drawn as HLG. Finished HDR and SDR do not.
    static func takesCameraAuto(_ source: VideoSource, track: VideoTrackFacts) -> Bool {
        switch source {
        case .log: true
        case .neutral: isHDR(transferFunction: track.colorTransferFunction)
        case .finished, .sdr: false
        }
    }

    private static func analyse(_ url: URL, recipe: EditRecipe) async throws -> AutoAdjustmentReading {
        let asset = AVURLAsset(url: url)
        return try await analyse(url, recipe: recipe, asset: asset, track: VideoTrackFacts.read(asset))
    }

    private static func analyse(_ url: URL, recipe: EditRecipe, asset: AVURLAsset, track: VideoTrackFacts) async throws -> AutoAdjustmentReading {
        let start = ContinuousClock.now
        let base = recipe.autoBase
        // What the recording is, detected or overridden (ADR 0071). A camera log clip is drawn
        // converted to HLG (ADR 0066): Auto reads that picture.
        let source = track.source(base.source)
        let sourceFields = ["source": source.logValue, "sourceChosen": base.source != nil ? "true" : "false"]
        let isLog = LogConversion(source) != nil
        let transfer = isLog ? AVVideoTransferFunction_ITU_R_2100_HLG : track.colorTransferFunction
        // A finished clip — one carrying Dolby Vision, as every iPhone HDR clip does, or marked so —
        // keeps its look: Auto makes no tone change (owner, 2026-11-29 and 2026-11-30).
        if source == .finished {
            let reading = AutoAdjustmentReading(
                result: AutoAdjustmentResult(recipe: base, deltaE: 0, renders: 0, developments: 0, stages: []),
                apple: nil,
                frames: 0,
                analysis: ContinuousClock.now - start,
                fit: .zero,
                leftFinished: true
            )
            OtosLog.rendering.noticeOperation("edit.auto", phase: "read", fields: reading.logFields.merging(sourceFields) { $1 }.merging([
                "kind": "finished", "transfer": transfer ?? "unknown", "path": url.path(percentEncoded: false),
            ]) { $1 })
            return reading
        }
        let duration = track.duration.seconds
        let range = (start: max(0, recipe.trimStart ?? 0), end: min(duration, recipe.trimEnd ?? duration))
        // A camera's neutral HDR, or log drawn as HLG: camera Auto (ADR 0076), one owner per kind.
        if takesCameraAuto(source, track: track) {
            let frames = try await CameraAuto.frames(
                url: url, track: track, base: base, times: CameraAuto.frameTimes(from: range.start, to: range.end)
            )
            let analysed = ContinuousClock.now
            let camera = try CameraAuto.read(frames: frames, ev100: track.exposureValue100, base: base)
            let reading = AutoAdjustmentReading(
                result: camera.result, apple: nil, frames: frames.count, analysis: analysed - start, fit: ContinuousClock.now - analysed,
                camera: camera.planned
            )
            OtosLog.rendering.noticeOperation("edit.auto", phase: "read", fields: reading.logFields.merging(sourceFields) { $1 }
                .merging(camera.planned.fields) { $1 }.merging([
                    "kind": "cameraVideo",
                    "queue": String(cString: __dispatch_queue_get_label(nil)),
                    "transfer": transfer ?? "unknown",
                    "path": url.path(percentEncoded: false),
                ]) { $1 })
            return reading
        }
        let times = sampleTimes(from: range.start, to: range.end)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: frameLongEdge, height: frameLongEdge)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.dynamicRangePolicy = .forceSDR
        // The frames are drawn as the edit pane shows them, through the video's composition with
        // no adjustment: its turn, flip and crop (`VideoEditComposition`); nil draws the recorded
        // frames.
        generator.videoComposition = VideoEditComposition.make(for: track, recipe: base)
        var read: [(time: Double, image: CIImage)] = []
        for await result in generator.images(for: times.map { CMTime(seconds: $0, preferredTimescale: 600) }) {
            do {
                let image = try result.image
                read.append((result.requestedTime.seconds, CIImage(cgImage: image)))
            } catch {
                OtosLog.rendering.noticeOperation("edit.auto", phase: "frameFailed", fields: [
                    "time": String(format: "%.3f", result.requestedTime.seconds), "error": String(describing: error),
                    "path": url.path(percentEncoded: false),
                ])
            }
        }
        guard !read.isEmpty else { throw VideoAutoAdjustmentError.noFrames }
        let frames = read.sorted { $0.time < $1.time }.map(\.image)

        let context = CIContext(options: [.cacheIntermediates: false])
        let fit = AutoAdjustmentFit(context: context, metric: .cielab)
        let stride = max(1, frames.count / mosaicFrames)
        let chosen = Swift.stride(from: 0, to: frames.count, by: stride).prefix(mosaicFrames).map { frames[$0] }
        let mosaic = fit.cached(fit.mosaic(chosen, longEdge: mosaicFrameLongEdge))
        let apple = AppleAuto.median(frames.map { AppleAuto(reading: fit.cached($0)) })
        let analysed = ContinuousClock.now
        let sliders = AutoAdjustmentFit.sliders(for: apple)
        let result = fit.fit(
            mosaic,
            toward: apple.applied(to:),
            sliders: sliders,
            start: AutoAdjustmentFit.start(apple, sliders),
            base: base,
            longEdge: .infinity,
            faces: apple
        )
        let reading = AutoAdjustmentReading(result: result, apple: apple, frames: frames.count, analysis: analysed - start, fit: ContinuousClock.now - analysed)
        OtosLog.rendering.noticeOperation("edit.auto", phase: "read", fields: reading.logFields.merging(sourceFields) { $1 }.merging([
            "kind": "sdrVideo",
            // Where the blocking analysis ran: never the cooperative pool (issue #47).
            "queue": String(cString: __dispatch_queue_get_label(nil)),
            "transfer": transfer ?? "unknown",
            "frame": "\(Int(mosaic.extent.width))x\(Int(mosaic.extent.height))",
            "path": url.path(percentEncoded: false),
        ]) { $1 })
        return reading
    }
}

nonisolated enum VideoAutoAdjustmentError: Error, Equatable {
    case noVideoTrack
    case noFrames
}
