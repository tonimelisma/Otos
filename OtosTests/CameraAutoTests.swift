import AVFoundation
import CoreImage
import Foundation
@testable import OtosKit
import Testing

/// Camera video Auto (ADR 0076): the plan both exposure rules make (S5–S8 of
/// `docs/research/2026-11-30-default-look-for-camera-hlg.md`), the local contrast gain it reads,
/// the slider values it becomes, and how close the sliders draw the plan's look.
@Suite(.testScope)
struct CameraAutoTests {
    // Validates: APP-110
    /// A backlit daylight clip — a dark subject under a bright sky, metered at EV100 13 — asks a
    /// large lift of round 3's median target. The bounded lift holds it to a stop over G0; the
    /// scene key places the log-average at its key. Both keep p99 within the iPhone's cap.
    @Test func bothRulesPlanABacklitDaylightClip() async throws {
        let samples = Self.scene(dark: 0.02, bright: 2.4, brightShare: 0.12)
        let (bounded, keyed) = try await Self.offPool {
            try (
                CameraAutoPlanner.plan(samples: samples, ev100: 13, rule: .boundedLift),
                CameraAutoPlanner.plan(samples: samples, ev100: 13, rule: .sceneKey)
            )
        }
        #expect(bounded.rule == .boundedLift && keyed.rule == .sceneKey)
        #expect(bounded.gain <= CameraExposure.baseGain * 2 + 1e-9, "\(bounded.logValue)")
        #expect(bounded.gain != keyed.gain)
        let cap = CameraExposure.p99Cap(effectiveLux: CameraExposure.illuminance(ev100: 13), cameraP99: 0, cameraClipped: true)
        for plan in [bounded, keyed] {
            let drawn = try await Self.offPool { try CameraAutoPlanner.statistics(samples: samples, plan: plan) }
            #expect(drawn.p99 <= cap * 1.01, "\(plan.logValue): p99 \(drawn.p99) over \(cap)")
            #expect(drawn.median > 0)
        }
    }

    // Validates: APP-110
    /// A night exterior — dark everywhere but its lamps, at EV100 −1 — is night-like: its shadows
    /// are not lifted (no lifting fit), and its lamps stay within the cap.
    @Test func aNightClipKeepsItsShadows() async throws {
        let samples = Self.scene(dark: 0.004, bright: 3.2, brightShare: 0.015)
        for rule in CameraExposure.Rule.allCases {
            let plan = try await Self.offPool { try CameraAutoPlanner.plan(samples: samples, ev100: -1, rule: rule) }
            #expect(plan.shadows == 1 && plan.betaLift == plan.betaDarken, "\(plan.logValue)")
        }
    }

    // Validates: APP-110
    /// The tone mapper's raw gain the planner reads: within a fiftieth of a stop of none at
    /// strength 1 (16 levels' interpolation; the stage draws no gain there at all); at 0.3, a lift
    /// for the dark half of a two-region frame and a darkening for its bright half.
    @Test func thePlannerReadsTheToneMappersGain() async throws {
        let samples = Self.scene(dark: 0.01, bright: 1.5, brightShare: 0.5)[0]
        let setting = CameraAutoTarget.localContrast(gain: 1, betaDarken: 0.3, betaLift: 0.3, shadows: 0, highlights: 0)
        let read = try await Self.offPool {
            try LocalContrastAnalysis.deltas(guide: samples.logDomain, grid: samples.grid, setting: setting, betas: [1, 0.3])
        }
        #expect(read.deltas[0].allSatisfy { abs($0) < 0.02 }, "\(read.deltas[0].map { abs($0) }.max() ?? 0)")
        let dark = zip(samples.luminance, read.deltas[1]).filter { $0.0 < 0.1 }.map(\.1)
        let bright = zip(samples.luminance, read.deltas[1]).filter { $0.0 > 1 }.map(\.1)
        #expect(dark.reduce(0, +) / Float(dark.count) > 0.5)
        #expect(bright.reduce(0, +) / Float(bright.count) < -0.5)
    }

    // Validates: APP-110
    /// The plan becomes the sliders: Exposure is log2 of its gain in display light (BT.2100's OOTF,
    /// 1.2 stops a scene stop); Highlights and Shadows scale the tone mapper's halves by
    /// (1 − β) / (1 − 0.4), the darkening half as negative Highlights, the lifting half signed by
    /// its scale; a half at no strength is 0, and every value stays in its slider's range.
    @Test func thePlanBecomesTheSliders() {
        let plan = CameraAutoPlan(rule: .sceneKey, gain: 4, betaDarken: 0.55, betaLift: 0.7, shadows: -0.5, highlights: 1)
        let sliders = CameraAuto.sliders(for: plan)
        #expect(abs(sliders.exposure - 2.4) < 1e-6)
        #expect(abs(sliders.highlights + 75) < 1e-4)
        #expect(abs(sliders.shadows + 25) < 1e-4)
        let none = CameraAuto.sliders(for: CameraAutoPlan(rule: .sceneKey, gain: 1, betaDarken: 1, betaLift: 1, shadows: 1, highlights: 0))
        #expect(none == CameraAuto.PlannedSliders(exposure: 0, highlights: 0, shadows: 0))
        // Issue #71: a plan asking +4.54 stops, as the reference set's high-contrast clip does, gets
        // them on Exposure's −5…+5; one asking more gets the slider's end.
        let bright = CameraAuto.sliders(for: CameraAutoPlan(rule: .sceneKey, gain: pow(2, 4.54 / 1.2), betaDarken: 1, betaLift: 1, shadows: 1, highlights: 0))
        #expect(abs(bright.exposure - 4.54) < 1e-6, "\(bright)")
        let strong = CameraAuto.sliders(for: CameraAutoPlan(rule: .boundedLift, gain: 64, betaDarken: 0.15, betaLift: 0.15, shadows: 1, highlights: 1))
        #expect(strong == CameraAuto.PlannedSliders(exposure: 5, highlights: -100, shadows: 100))
    }

    // Validates: APP-110
    /// The mapping's ground: the tone mapper's gain is (1 − β) times one function of the picture,
    /// so Highlights and Shadows at (1 − β) / 0.6 × 100 draw what a half at slope β draws.
    @Test func aSliderAtTheMappedStrengthIsAHalfAtItsSlope() {
        let picture = AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops.map { $0 + 1 }, width: 192, height: 128)
        let beta = 0.55
        let strength = CameraAuto.strength(beta: beta) * 100
        let peak = LocalContrast.peak(of: picture)
        var atSlope = LocalContrast.Setting.sliders(shadows: 100, highlights: -100, peak: peak)
        atSlope.betaLift = Float(beta)
        atSlope.betaDarken = Float(beta)
        atSlope.shadows = 1
        atSlope.highlights = 1
        let slider = LocalContrast.applied(shadows: strength, highlights: -strength, peak: peak, to: picture)
        let half = LocalContrast.applied(atSlope, to: picture)
        let colors = AutoAdjustmentFit().colors([slider, half, picture])
        #expect(meanDeltaE(colors[0], colors[1]) < 0.05, "\(meanDeltaE(colors[0], colors[1]))")
        #expect(meanDeltaE(colors[0], colors[2]) > 1, "the halves act")
    }

    // Validates: APP-110
    /// On a camera's HLG clip, Auto's sliders draw the plan's look through the specification's
    /// curve and chroma (`CameraAutoTarget`) within a few ΔE_ITP, on the fit's mosaic and on each
    /// frame at a preview's size, with Contrast near the look's mid slope (1.3 is +60).
    @Test func theSlidersDrawThePlansLook() async throws {
        let url = try makeTestDirectory().appending(path: "camera.mov")
        try await AutoAdjustmentFixtures.writeClip(to: url, stops: AutoAdjustmentFixtures.cameraDaylightStops, hlg: true)
        let track = try await VideoTrackFacts.read(AVURLAsset(url: url))
        let frames = try await Self.offPool {
            try await CameraAuto.frames(url: url, track: track, base: .neutral, times: CameraAuto.frameTimes(from: 0, to: track.duration.seconds))
        }
        #expect(frames.count == 4)
        let camera = try await Self.offPool { try CameraAuto.read(frames: frames, ev100: 11, base: .neutral) }
        #expect(camera.planned.plan.rule == .sceneKey)
        #expect(camera.result.deltaE < 4, "fit ΔE_ITP \(camera.result.deltaE)")
        #expect(abs(camera.result.recipe.contrast - 60) < 40, "\(camera.result.recipe)")
        let fit = AutoAdjustmentFit(metric: .ictcp)
        for frame in frames {
            let target = try CameraAutoTarget.applied(camera.planned.plan, to: frame)
            let slider = ImageRenderer.applying(camera.result.recipe, toDevelopedRAW: false, frame)
            let colors = fit.colors([target, slider])
            #expect(meanDeltaE(colors[0], colors[1]) < 5, "frame ΔE_ITP \(meanDeltaE(colors[0], colors[1]))")
        }
    }

    // Validates: APP-110
    /// The deterministic twin of camera Auto's cost per clip: four frames read, a plan of at most
    /// a few dozen statistics passes, and a slider fit of a bounded number of renders on a mosaic
    /// of four frames at 256 px.
    @Test func aReadingsCostIsBounded() async throws {
        let url = try makeTestDirectory().appending(path: "camera.mov")
        try await AutoAdjustmentFixtures.writeClip(to: url, stops: AutoAdjustmentFixtures.cameraDaylightStops, hlg: true)
        let reading = try await VideoAutoAdjustment.read(url, recipe: .neutral)
        let camera = try #require(reading.camera)
        #expect(reading.frames == 4)
        #expect(Int(camera.fields["statistics"] ?? "") ?? .max <= 40, "\(camera.fields)")
        #expect(reading.result.renders <= 160, "\(reading.result.renders) renders")
        #expect(CameraAuto.mosaicFrameLongEdge == 256)
    }

    // Validates: APP-110
    /// The deterministic twin of the stage's cost: a frame's analysis runs on a grid of at most
    /// 960 × 540 whatever the frame's size, at 16 levels, and a plan reads four frames.
    @Test func aFramesStageIsBoundedWhateverItsSize() {
        for size in [CGSize(width: 3840, height: 2160), CGSize(width: 7680, height: 4320)] {
            let grid = LocalContrast.grid(for: size)
            #expect(grid.width == 960 && grid.height == 540)
        }
        #expect(CameraAutoTarget.intensityLevels == 16)
        #expect(CameraAutoPlanner.frameFractions == [0.10, 0.35, 0.60, 0.85])
    }

    // Validates: APP-110
    /// A frame's samples (S2): per grid texel, the first pixel's luminance and the mean over its
    /// footprint of log2 luminance clamped to the stage's domain, here for a frame whose
    /// footprint is about two pixels wide, top row first.
    @Test func aFramesSamplesAreItsFootprintsFirstPixelAndMeanLog() throws {
        let width = 1930, height = 6
        var gray = [Float]()
        for row in 0 ..< height {
            for column in 0 ..< width {
                gray.append(Float(pow(2, -14 + Double((column * 7 + row * 13) % 23))))
            }
        }
        // A bitmap's first row is the picture's top, in Core Image as in a CGImage.
        let rgba: [Float] = gray.flatMap { value -> [Float] in [value, value, value, 1] }
        let frame = CIImage(
            bitmapData: rgba.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
            size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: nil
        )
        #expect(frame.extent == CGRect(x: 0, y: 0, width: width, height: height))
        let samples = try CameraFrameSamples(scene: frame, context: CIContext(options: [.cacheIntermediates: false]))
        let grid = samples.grid
        #expect(grid.width == 960 && grid.height == 3)
        let footprintX = Double(width) / Double(grid.width), footprintY = Double(height) / Double(grid.height)
        let logMin = Double(CameraAutoTarget.logMin), logRange = Double(CameraAutoTarget.logRange)
        var worst = (luminance: 0.0, log: 0.0)
        for qy in 0 ..< grid.height {
            let y0 = min(Int(Double(qy) * footprintY), height - 1)
            let y1 = min(max(Int((Double(qy + 1) * footprintY).rounded(.up)), y0 + 1), height)
            for qx in 0 ..< grid.width {
                let x0 = min(Int(Double(qx) * footprintX), width - 1)
                let x1 = min(max(Int((Double(qx + 1) * footprintX).rounded(.up)), x0 + 1), width)
                var sum = 0.0
                for row in y0 ..< y1 {
                    for column in x0 ..< x1 {
                        sum += min(max(log2(Double(gray[row * width + column])), logMin), logMin + logRange)
                    }
                }
                let expected = (sum / Double((x1 - x0) * (y1 - y0)) - logMin) / logRange
                let index = qy * grid.width + qx
                worst.log = max(worst.log, abs(Double(samples.logDomain[index]) - expected))
                let first = Double(gray[y0 * width + x0])
                worst.luminance = max(worst.luminance, abs(Double(samples.luminance[index]) - first) / first)
            }
        }
        #expect(worst.log < 1e-5 && worst.luminance < 1e-5, "\(worst)")
    }

    // MARK: Fixtures

    /// Four frames of a 64 × 36 scene: `dark` scene light with a gentle texture, and a block of
    /// `bright` covering `brightShare` of it at the top.
    static func scene(dark: Double, bright: Double, brightShare: Double) -> [CameraFrameSamples] {
        let grid = LocalContrast.grid(for: CGSize(width: 64, height: 36))
        let brightRows = Int((Double(grid.height) * brightShare).rounded())
        return (0 ..< 4).map { frame in
            var luminance = [Float]()
            for row in 0 ..< grid.height {
                for column in 0 ..< grid.width {
                    let texture = 1 + 0.2 * sin(Double(column + frame) * 0.7) * cos(Double(row) * 0.5)
                    luminance.append(Float((row < brightRows ? bright : dark) * texture))
                }
            }
            let logMin = Double(CameraAutoTarget.logMin), range = Double(CameraAutoTarget.logRange)
            let domain = luminance.map { Float((min(max(log2(Double($0)), logMin), logMin + range) - logMin) / range) }
            return CameraFrameSamples(grid: grid, luminance: luminance, logDomain: domain)
        }
    }

    /// `work` off the cooperative pool, on camera Auto's one blocking queue
    /// (`cameraAutoBlockingQueue`): the planner waits on the GPU and AVFoundation, as the app
    /// runs it on a queue of its own.
    static func offPool<Value: Sendable>(_ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withTaskExecutorPreference(cameraAutoBlockingQueue) {
            try await work()
        }
    }
}
