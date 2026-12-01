import AVFoundation
import CoreImage
import Foundation
@testable import OtosKit
import Testing

/// The default look's stage for a camera's neutral HLG and log video (ADR 0074): the plan both
/// exposure rules make (S5–S8 of `docs/research/2026-11-30-default-look-for-camera-hlg.md`), the
/// local contrast gain it reads, and the composition that draws it.
@Suite(.testScope)
struct CameraRenderingTests {
    // Validates: APP-111
    /// A backlit daylight clip — a dark subject under a bright sky, metered at EV100 13 — asks a
    /// large lift of round 3's median target. The bounded lift holds it to a stop over G0; the
    /// scene key places the log-average at its key. Both keep p99 within the iPhone's cap.
    @Test func bothRulesPlanABacklitDaylightClip() async throws {
        let samples = Self.scene(dark: 0.02, bright: 2.4, brightShare: 0.12)
        let (bounded, keyed) = try await Self.offPool {
            try (
                CameraRenderingPlanner.plan(samples: samples, ev100: 13, rule: .boundedLift),
                CameraRenderingPlanner.plan(samples: samples, ev100: 13, rule: .sceneKey)
            )
        }
        #expect(bounded.rule == .boundedLift && keyed.rule == .sceneKey)
        #expect(bounded.gain <= CameraExposure.baseGain * 2 + 1e-9, "\(bounded.logValue)")
        #expect(bounded.gain != keyed.gain)
        let cap = CameraExposure.p99Cap(effectiveLux: CameraExposure.illuminance(ev100: 13), cameraP99: 0, cameraClipped: true)
        for plan in [bounded, keyed] {
            let drawn = try await Self.offPool { try CameraRenderingPlanner.statistics(samples: samples, plan: plan) }
            #expect(drawn.p99 <= cap * 1.01, "\(plan.logValue): p99 \(drawn.p99) over \(cap)")
            #expect(drawn.median > 0)
        }
    }

    // Validates: APP-111
    /// A night exterior — dark everywhere but its lamps, at EV100 −1 — is night-like: its shadows
    /// are not lifted (no lifting fit), and its lamps stay within the cap.
    @Test func aNightClipKeepsItsShadows() async throws {
        let samples = Self.scene(dark: 0.004, bright: 3.2, brightShare: 0.015)
        for rule in CameraExposure.Rule.allCases {
            let plan = try await Self.offPool { try CameraRenderingPlanner.plan(samples: samples, ev100: -1, rule: rule) }
            #expect(plan.shadows == 1 && plan.betaLift == plan.betaDarken, "\(plan.logValue)")
        }
    }

    // Validates: APP-111
    /// The tone mapper's raw gain the planner reads: within a fiftieth of a stop of none at
    /// strength 1 (16 levels' interpolation; the stage draws no gain there at all); at 0.3, a lift
    /// for the dark half of a two-region frame and a darkening for its bright half.
    @Test func thePlannerReadsTheToneMappersGain() async throws {
        let samples = Self.scene(dark: 0.01, bright: 1.5, brightShare: 0.5)[0]
        let setting = CameraRendering.localContrast(gain: 1, betaDarken: 0.3, betaLift: 0.3, shadows: 0, highlights: 0)
        let read = try await Self.offPool {
            try LocalContrastAnalysis.deltas(guide: samples.logDomain, grid: samples.grid, setting: setting, betas: [1, 0.3])
        }
        #expect(read.deltas[0].allSatisfy { abs($0) < 0.02 }, "\(read.deltas[0].map { abs($0) }.max() ?? 0)")
        let dark = zip(samples.luminance, read.deltas[1]).filter { $0.0 < 0.1 }.map(\.1)
        let bright = zip(samples.luminance, read.deltas[1]).filter { $0.0 > 1 }.map(\.1)
        #expect(dark.reduce(0, +) / Float(dark.count) > 0.5)
        #expect(bright.reduce(0, +) / Float(bright.count) < -0.5)
    }

    // Validates: APP-111
    /// A plan is read from four frames of the clip and is the same every time it is made.
    @Test func aClipsPlanIsReadFromFourFramesAndRepeats() async throws {
        let url = try makeTestDirectory().appending(path: "camera.mov")
        try await AutoAdjustmentFixtures.writeClip(to: url, stops: AutoAdjustmentFixtures.cameraDaylightStops, hlg: true)
        let track = try await VideoTrackFacts.read(AVURLAsset(url: url))
        #expect(track.detectedSource == .neutral)
        let frames = try await Self.offPool { try await CameraRenderingPlanner.frames(url: url, track: track, source: .neutral) }
        #expect(frames.count == 4)
        let first = try await CameraRenderingPlanner.plan(url: url, track: track, source: .neutral, rule: .boundedLift)
        let second = try await CameraRenderingPlanner.plan(url: url, track: track, source: .neutral, rule: .boundedLift)
        #expect(first == second)
    }

    // Validates: APP-111
    /// The look stays off for video until an exposure rule is chosen; with one, a camera's neutral
    /// HLG clip gets a plan and a composition even unedited, and its poster is the clip drawn
    /// with it: brighter than the camera's own rendering of this underexposed scene.
    @Test func aRuleTurnsTheLookOnForACamerasClip() async throws {
        let url = try makeTestDirectory().appending(path: "camera.mov")
        try await AutoAdjustmentFixtures.writeClip(to: url, stops: AutoAdjustmentFixtures.cameraDaylightStops, hlg: true)
        let track = try await VideoTrackFacts.read(AVURLAsset(url: url))
        #expect(DefaultLook.coversVideo == (CameraExposure.chosenRule != nil))
        #expect(try await VideoEditComposition.plan(url: url, track: track, recipe: .neutral, defaultLook: true, rule: nil) == nil)
        #expect(try await VideoEditComposition.plan(url: url, track: track, recipe: .neutral, defaultLook: false, rule: .boundedLift) == nil)
        #expect(try await VideoEditComposition.plan(
            url: url, track: track, recipe: EditRecipe(source: .finished), defaultLook: true, rule: .boundedLift
        ) == nil)
        let plan = try #require(try await VideoEditComposition.plan(url: url, track: track, recipe: .neutral, defaultLook: true, rule: .boundedLift))
        #expect(VideoEditComposition.make(for: track, recipe: .neutral, plan: plan) != nil)
        #expect(VideoEditComposition.make(for: track, recipe: .neutral, plan: nil) == nil)
        let looked = try #require(try await VideoEditComposition.poster(
            of: url, recipe: .neutral, defaultLook: true, longEdge: 160, rule: .boundedLift
        ))
        let plain = try #require(try await VideoEditComposition.poster(
            of: url, recipe: EditRecipe(exposure: 0.001), defaultLook: false, longEdge: 160, rule: .boundedLift
        ))
        #expect(meanLuminance(looked) > meanLuminance(plain) + 0.03, "\(meanLuminance(plain)) → \(meanLuminance(looked))")
    }

    // Validates: APP-111
    /// The deterministic twin of the stage's cost: a frame's analysis runs on a grid of at most
    /// 960 × 540 whatever the frame's size, at 16 levels, and a plan reads four frames.
    @Test func aFramesStageIsBoundedWhateverItsSize() {
        for size in [CGSize(width: 3840, height: 2160), CGSize(width: 7680, height: 4320)] {
            let grid = LocalContrast.grid(for: size)
            #expect(grid.width == 960 && grid.height == 540)
        }
        #expect(CameraRendering.intensityLevels == 16)
        #expect(CameraRenderingPlanner.frameFractions == [0.10, 0.35, 0.60, 0.85])
    }

    // Validates: APP-111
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
        let logMin = Double(CameraRendering.logMin), logRange = Double(CameraRendering.logRange)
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
            let logMin = Double(CameraRendering.logMin), range = Double(CameraRendering.logRange)
            let domain = luminance.map { Float((min(max(log2(Double($0)), logMin), logMin + range) - logMin) / range) }
            return CameraFrameSamples(grid: grid, luminance: luminance, logDomain: domain)
        }
    }

    /// `work` off the cooperative pool, on the default look's one blocking queue
    /// (`defaultLookBlockingQueue`): the planner waits on the GPU and AVFoundation, as the app
    /// runs it on a queue of its own.
    static func offPool<Value: Sendable>(_ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withTaskExecutorPreference(defaultLookBlockingQueue) {
            try await work()
        }
    }
}
