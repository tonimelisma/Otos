import AVFoundation
import CoreImage
import Foundation
import OSLog

/// Camera video Auto guide (issue #37, ADR 0076)
///
/// Auto for a camera's neutral HLG, and for log footage drawn converted to HLG (ADR 0066), sets
/// the visible sliders, as Auto does for every kind (ADR 0075): nothing renders under them. Its
/// values come from the specification the owner judged in rounds 1–5
/// (`docs/research/2026-11-30-default-look-for-camera-hlg.md`, S1–S8):
/// 1. Four frames, at 10, 35, 60 and 85 % of the trimmed range, drawn as the edit acts on them
///    (`VideoEditComposition` with no adjustment: upright, framed, a log clip converted).
/// 2. `CameraAutoPlanner` makes the clip's plan from them: the exposure gain by the scene key (the
///    bounded lift when the clip records no EV100) and the local contrast strengths, each half's.
/// 3. The plan becomes slider values (`sliders(for:)`): Exposure is log2 of the gain; Highlights
///    and Shadows scale the halves of the same local tone mapper (ADR 0072) whose strength the
///    plan chose.
/// 4. Contrast, Brightness, Black Point, Vibrance and Saturation are fitted (`AutoAdjustmentFit`,
///    ΔE_ITP) so the sliders' render of the frames matches the plan's render through the
///    specification's look (`CameraAutoTarget`): the mid slope 1.3, the shoulder and the chroma.
///
/// Blocking: reading frames waits on AVFoundation, the plan and the fit on the GPU and the CPU,
/// so a reading runs on its caller's queue (`VideoAutoAdjustment`'s), never the cooperative pool.
nonisolated enum CameraAuto {
    /// The long edge of each frame in the fit's mosaic.
    static let mosaicFrameLongEdge = 256.0
    /// The sliders the fit moves; Exposure, Highlights and Shadows come from the plan.
    static let fittedSliders: [AutoAdjustmentFit.Slider] = [.contrast, .brightness, .blackPoint, .vibrance, .saturation]
    /// Where the fit starts: Contrast at the look's mid slope, 1.3 (`LuminanceCurve.slope`).
    static let fitStart = fittedSliders.map { $0 == .contrast ? (CameraAutoTarget.slope - 1) * 200 : 0 }

    /// A Highlights or Shadows slider's strength for the plan's remap slope `beta` on that half:
    /// the tone mapper's gain is the remap's departure from identity, (1 − β) times the same
    /// function of the picture, and the sliders scale the gain at `LocalContrast.regionSlope`, so
    /// a slider at 100 is a half at that slope and (1 − β) / (1 − 0.4) × 100 is a half at β.
    static func strength(beta: Double) -> Double {
        (1 - beta) / (1 - Double(LocalContrast.regionSlope))
    }

    /// How many stops of display light a stop of scene light is: the plan's gain acts on scene light
    /// (3.74 · HLG⁻¹), Exposure on Core Image's decode, display light through BT.2100's OOTF,
    /// system gamma 1.2.
    static let displayStops = 1.2

    /// The plan's Exposure, Highlights and Shadows: log2 of the gain in display light, the darkening half's strength
    /// as negative Highlights, the lifting half's signed by its scale as Shadows, each within its
    /// slider's range.
    static func sliders(for plan: CameraAutoPlan) -> PlannedSliders {
        let exposure = AutoAdjustmentFit.Slider.exposure.range
        let other = AutoAdjustmentFit.Slider.highlights.range
        func clamped(_ value: Double, _ range: ClosedRange<Double>) -> Double {
            min(max(value, range.lowerBound), range.upperBound)
        }
        return PlannedSliders(
            exposure: clamped(displayStops * log2(plan.gain), exposure),
            highlights: clamped(-100 * plan.highlights * strength(beta: plan.betaDarken), other),
            shadows: clamped(100 * plan.shadows * strength(beta: plan.betaLift), other)
        )
    }

    /// The sliders a plan sets.
    struct PlannedSliders: Equatable, Sendable {
        var exposure: Double
        var highlights: Double
        var shadows: Double
    }

    /// `base` with the plan's Exposure, Highlights and Shadows.
    static func planned(_ plan: CameraAutoPlan, base: EditRecipe) -> EditRecipe {
        var recipe = base
        let values = sliders(for: plan)
        recipe.exposure = values.exposure
        recipe.highlights = values.highlights
        recipe.shadows = values.shadows
        return recipe
    }

    /// The fit of the sliders other than the plan's on `frames` (each in Core Image's working
    /// space as the composition draws it), toward the plan's render of them.
    static func fit(frames: [CIImage], plan: CameraAutoPlan, base: EditRecipe, fit: AutoAdjustmentFit) throws -> AutoAdjustmentResult {
        let mosaic = fit.cached(fit.mosaic(frames, longEdge: mosaicFrameLongEdge).settingContentHeadroom(frames.first?.contentHeadroom ?? 0))
        let target = try fit.cached(CameraAutoTarget.applied(plan, to: mosaic))
        return fit.fit(
            mosaic,
            toward: { _ in target },
            sliders: fittedSliders,
            start: fitStart,
            base: AutoAdjustmentFit.snapped(planned(plan, base: base), isRAW: false),
            longEdge: .infinity
        )
    }

    /// The times camera Auto reads in `range` (seconds): `CameraAutoPlanner.frameFractions` of it.
    static func frameTimes(from start: Double, to end: Double) -> [Double] {
        CameraAutoPlanner.frameFractions.map { start + (end - start) * $0 }
    }

    /// The frames at `times` of the clip at `url`, drawn through the composition `base` makes
    /// (upright, framed, a log clip converted), in Core Image's working space with their HDR.
    static func frames(url: URL, track: VideoTrackFacts, base: EditRecipe, times: [Double]) async throws -> [CIImage] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.dynamicRangePolicy = .matchSource
        generator.videoComposition = VideoEditComposition.make(for: track, recipe: base)
        var read: [(time: Double, image: CIImage)] = []
        for await result in generator.images(for: times.map { CMTime(seconds: $0, preferredTimescale: 600) }) {
            do {
                try read.append((result.requestedTime.seconds, CIImage(cgImage: result.image, options: [.expandToHDR: true])))
            } catch {
                OtosLog.rendering.noticeOperation("edit.auto", phase: "frameFailed", fields: [
                    "time": String(format: "%.3f", result.requestedTime.seconds), "error": String(describing: error),
                    "path": url.path(percentEncoded: false),
                ])
            }
        }
        guard !read.isEmpty else { throw CameraAutoError.noFrames }
        return read.sorted { $0.time < $1.time }.map(\.image)
    }

    /// A clip's plan, what it draws, and its cost's log fields.
    struct Planned: Equatable, Sendable {
        var plan: CameraAutoPlan
        var diagnostics: CameraAutoDiagnostics
        var fields: [String: String]
    }

    /// Camera Auto for `frames` of a clip that records `ev100`: the plan, then the sliders.
    static func read(frames: [CIImage], ev100: Double?, base: EditRecipe) throws -> (result: AutoAdjustmentResult, planned: Planned) {
        let context = CIContext(options: [.cacheIntermediates: false])
        let planStart = ContinuousClock.now
        let samples = try frames.map { try CameraFrameSamples(scene: CameraAutoTarget.scene(from: $0), context: context) }
        var planned = try CameraAutoPlanner.planned(samples: samples, ev100: ev100)
        let made = ContinuousClock.now
        let result = try fit(frames: frames, plan: planned.plan, base: base, fit: AutoAdjustmentFit(context: context, metric: .ictcp))
        planned.fields.merge([
            "plan": planned.plan.logValue,
            "rendered": planned.diagnostics.logValue,
            "ev100": ev100.map { String(format: "%.2f", $0) } ?? "unknown",
            "planMs": "\(DiagnosticsTiming.milliseconds(from: planStart, to: made))",
            "sliderFitMs": "\(DiagnosticsTiming.milliseconds(since: made))",
        ]) { $1 }
        return (result, planned)
    }
}
