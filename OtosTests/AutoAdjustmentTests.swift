import CoreImage
import Foundation
@testable import OtosKit
import Testing

/// Auto's analysis (ADR 0068): Apple's Auto reproduced through Otos's own sliders for photos and
/// SDR video, the iPhone-matched exposure for HDR video, on generated pictures and clips.
@Suite(.testScope)
struct AutoAdjustmentTests {
    private let context = CIContext(options: [.cacheIntermediates: false])

    // Validates: APP-105
    /// The fit can find what made a look: a scene edited with known sliders is the target, and
    /// the fit, starting from nothing, lands on a recipe that renders it within a fraction of a
    /// just-visible difference. It searches Exposure over the slider's whole −5…+5: a very dark
    /// scene made with Exposure +4.6 is found at +4.6, not held at +4.
    @Test func theFitFindsTheSlidersThatMadeALook() {
        let scene = AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops)
        let made = EditRecipe(exposure: 1.2, contrast: 15, shadows: 30, vibrance: 20, saturation: -10)
        let sliders: [AutoAdjustmentFit.Slider] = [.exposure, .contrast, .highlights, .shadows, .vibrance, .saturation]
        let result = AutoAdjustmentFit(context: context).fit(
            scene,
            toward: { ImageRenderer.applying(made, toDevelopedRAW: false, $0) },
            sliders: sliders,
            start: sliders.map { _ in 0 }
        )
        #expect(result.deltaE < 0.5, "ΔE \(result.deltaE)")
        #expect(abs(result.recipe.exposure - 1.2) < 0.15)

        let darkScene = AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops.map { $0 - 4 })
        let bright = EditRecipe(exposure: 4.6)
        let far = AutoAdjustmentFit(context: context).fit(
            darkScene,
            toward: { ImageRenderer.applying(bright, toDevelopedRAW: false, $0) },
            sliders: [.exposure],
            start: [0]
        )
        #expect(abs(far.recipe.exposure - 4.6) < 0.1, "\(far.recipe.exposure)")
        #expect(far.deltaE < 0.5, "ΔE \(far.deltaE)")
    }

    // Validates: APP-105
    /// A dark photo: Apple's Auto brightens it, and the sliders reproduce Apple's result within a
    /// just-visible difference, with a raised exposure and no white balance (Apple balances color
    /// only through a face). The fit's renders are bounded: it is a button's work. Shadows and
    /// Highlights respond from their first step (ADR 0072), so the search moves them where it once
    /// held them still in the old filter's dead zone: 47 renders here.
    @Test func aDarkStillIsFittedToApplesAuto() async throws {
        let scene = AutoAdjustmentFit(context: context).cached(
            AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops)
        )
        // Apple's Auto waits on Vision's face detection: off the pool (`offThePool`).
        let apple = try await offThePool { AppleAuto(reading: scene) }
        let curve = try #require(apple.toneCurve, "Apple's Auto brightens a dark picture with a tone curve")
        #expect(curve[2].y > curve[2].x)
        let result = AutoAdjustmentFit(context: context).fitStill(scene, apple: apple)
        #expect(result.deltaE < 1.5, "ΔE \(result.deltaE)")
        #expect(result.recipe.exposure > 0.2)
        #expect(result.recipe.temperature == nil && result.recipe.tint == nil)
        #expect(result.renders <= 50, "renders \(result.renders)")
    }

    // Validates: APP-105
    /// Apple's Auto blocks its thread until Vision's face detection comes back, so read on the
    /// cooperative pool it is reported as a fault naming its queue: there, such waits held every
    /// thread of a 3-core runner while the work they waited for got none (PR 85's CI).
    @Test func applesAutoReadOnThePoolIsReported() async throws {
        let started = Date()
        let scene = AutoAdjustmentFit(context: context).cached(
            AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops)
        )
        let queue = try await onAQueueLabelledAsThePool { _ = AppleAuto(reading: scene) }
        let reported = try LoggedLines.read(.rendering, since: started, prefix: "op=auto.apple phase=onCooperativePool", naming: queue)
        #expect(reported.count == 1, "Apple's Auto read on the pool was not reported")
    }

    // Validates: APP-105
    /// A RAW's pipeline is fitted through its own development: here a stand-in whose exposure
    /// rolls its highlights off and whose white balance is stronger than a still's, toward an
    /// Auto with a face balance, a tone curve and shadows. The result lands close to the target,
    /// in the RAW's own kelvin and tint, with a bounded number of developments.
    @Test func aRAWIsFittedThroughItsOwnDevelopment() throws {
        let scene = AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops, width: 192, height: 128)
        let asShot = (temperature: 5200.0, tint: 6.0)
        let develop = AutoAdjustmentFixtures.develop(scene, asShot: asShot)
        let apple = AppleAuto(
            faceBalance: .init(origI: 0.15, origQ: 0.01, strength: 1, warmth: 0.5),
            vibrance: 0.1,
            toneCurve: [CGPoint(x: 0, y: 0), CGPoint(x: 0.1, y: 0.12), CGPoint(x: 0.3, y: 0.38), CGPoint(x: 0.6, y: 0.7), CGPoint(x: 1, y: 1)],
            shadowAmount: 0.2,
            highlightAmount: 1
        )
        let fit = AutoAdjustmentFit(context: context)
        let start = fit.cached(develop(EditRecipe(temperature: asShot.temperature, tint: asShot.tint)))
        let before = meanDeltaE(fit.colors([start])[0], fit.colors([apple.applied(to: start)])[0])

        let result = try fit.fitRAW(develop: develop, asShotWhite: asShot, apple: apple)

        #expect(result.deltaE < before / 3, "ΔE \(result.deltaE) from \(before)")
        let kelvin = try #require(result.recipe.temperature)
        #expect(kelvin > 2000 && kelvin < 50000 && kelvin != asShot.temperature)
        #expect(result.recipe.tint != nil)
        #expect(result.developments <= 20, "developments \(result.developments)")
    }

    // Validates: APP-105
    /// Auto sets every adjustment but straighten and crop: what it starts from keeps the turn,
    /// flip, straighten, crop, trim and the source override, and nothing else.
    @Test func autoKeepsGeometryAndTrimAndNothingElse() {
        let crop = EditCrop(left: 0.1, top: 0.2, width: 0.5, height: 0.6)
        let edited = EditRecipe(
            exposure: 1, contrast: 20, highlights: -30, shadows: 10, temperature: 4000, tint: 5,
            vibrance: 7, saturation: 3, vignette: -20, sharpening: 40, noiseReduction: 30,
            lensCorrection: false, quarterTurns: 1, flipHorizontal: true, straighten: 2.5,
            crop: crop, trimStart: 1, trimEnd: 4, source: .neutral
        )
        let expected = EditRecipe(
            quarterTurns: 1, flipHorizontal: true, straighten: 2.5, crop: crop, trimStart: 1, trimEnd: 4, source: .neutral
        )
        #expect(edited.autoBase == expected)
    }

    // Validates: APP-105
    /// Every light and color slider is fitted, Brightness and Black Point included; white balance
    /// only when Apple balances a face.
    @Test func whiteBalanceMovesOnlyForAFaceBalance() {
        let plain = AutoAdjustmentFit.sliders(for: AppleAuto(vibrance: 0.1))
        #expect(!plain.contains(.temperature))
        #expect(plain.contains(.brightness) && plain.contains(.blackPoint))
        let faced = AppleAuto(faceBalance: .init(origI: 0.1, origQ: 0, strength: 1, warmth: 0.5))
        #expect(AutoAdjustmentFit.sliders(for: faced).contains(.temperature))
        #expect(AutoAdjustmentFit.sliders(for: faced).contains(.tint))
    }

    // Validates: APP-105
    /// When Apple balances a face, the tenth of the picture its face balance changes most — the
    /// skin — carries half the fit's weight; the weights average one.
    @Test func aFaceBalancesSkinCarriesHalfTheFit() throws {
        let changes = (0 ..< 100).map { Float($0 < 90 ? 0.1 : 3) }
        let weights = try #require(AutoAdjustmentFit.faceWeights(changes: changes))
        let skin = weights[90...].reduce(0, +), total = weights.reduce(0, +)
        #expect(abs(skin / total - 0.5) < 1e-4)
        #expect(abs(total / 100 - 1) < 1e-4)
        #expect(AutoAdjustmentFit.faceWeights(changes: [Float](repeating: 0, count: 100)) == nil)
    }

    // Validates: APP-105
    /// A video's Auto is the median of its frames': a filter Apple used on fewer than half of
    /// them is left out, and each input is the median of the frames that used it.
    @Test func aVideosAppleAutoIsTheMedianOfItsFrames() {
        let curve = { (y: Double) in [CGPoint(x: 0, y: 0), CGPoint(x: 0.25, y: y), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.75, y: 0.75), CGPoint(x: 1, y: 1)] }
        let frames = [
            AppleAuto(vibrance: 0.1, toneCurve: curve(0.30)),
            AppleAuto(vibrance: 0.3, toneCurve: curve(0.20), shadowAmount: 0.2),
            AppleAuto(vibrance: 0.2, toneCurve: curve(0.40)),
            AppleAuto(faceBalance: .init(origI: 0.1, origQ: 0, strength: 1, warmth: 0.5), toneCurve: curve(0.35), shadowAmount: 0.4),
        ]
        let median = AppleAuto.median(frames)
        #expect(abs((median.vibrance ?? 0) - 0.2) < 1e-9)
        #expect(abs((median.toneCurve?[1].y ?? 0) - 0.325) < 1e-9)
        #expect(abs((median.shadowAmount ?? 0) - 0.3) < 1e-9)
        #expect(median.faceBalance == nil)
    }

    // Validates: APP-105
    /// A video's frames are the middles of 48 equal slices of its trimmed range.
    @Test func framesAreSampledOverTheTrimmedRange() {
        let times = VideoAutoAdjustment.sampleTimes(from: 2, to: 6)
        #expect(times.count == 48)
        #expect(abs(times[0] - (2 + 4.0 / 96)) < 1e-9)
        #expect(abs(times[47] - (6 - 4.0 / 96)) < 1e-9)
    }

    // Validates: APP-105, APP-110
    /// A camera's neutral HLG clip that exposes 2.6 stops under iPhone video gets camera Auto
    /// (ADR 0076): four frames of its trimmed range planned, the plan's gain as Exposure — a lift,
    /// by the bounded lift since the clip records no EV100 — and Highlights and Shadows as the
    /// plan's strengths, with the trim kept. It is also the deterministic twin of camera Auto's
    /// cost per clip: a plan of at most a few dozen statistics passes, and a slider fit of a
    /// bounded number of renders on a mosaic of four frames at 256 px.
    @Test func aCameraHLGClipGetsCameraAuto() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "auto-hlg-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await AutoAdjustmentFixtures.writeClip(to: url, stops: AutoAdjustmentFixtures.cameraDaylightStops, hlg: true, frames: 60)

        let reading = try await VideoAutoAdjustment.read(url, recipe: EditRecipe(trimEnd: 4.5))

        #expect(reading.apple == nil)
        let camera = try #require(reading.camera)
        #expect(camera.plan.rule == .boundedLift)
        #expect(reading.frames == 4)
        let planned = CameraAuto.sliders(for: camera.plan)
        #expect(reading.recipe.exposure == (planned.exposure * 100).rounded() / 100)
        #expect(reading.recipe.exposure > 1, "exposure \(reading.recipe.exposure)")
        #expect(reading.recipe.highlights == planned.highlights.rounded() && reading.recipe.shadows == planned.shadows.rounded())
        #expect(reading.recipe.trimEnd == 4.5)
        #expect(Int(camera.fields["statistics"] ?? "") ?? .max <= 40, "\(camera.fields)")
        #expect(reading.result.renders <= 160, "\(reading.result.renders) renders")
        #expect(CameraAuto.mosaicFrameLongEdge == 256)
    }

    // Validates: APP-105
    /// A finished clip — Dolby Vision, as every iPhone HDR clip is — keeps its look: Auto makes
    /// no tone change and keeps the clip's framing. The same clip without Dolby Vision is a
    /// camera's neutral HLG and gets camera Auto. The source override decides both ways: the
    /// Dolby Vision clip overridden as Neutral HLG gets camera Auto, and the camera's HLG
    /// overridden as Finished gets no tone change.
    @Test func aFinishedClipIsLeftAsItIsUnlessItsSourceIsOverridden() async throws {
        let directory = try makeTestDirectory()
        let graded = directory.appending(path: "graded.mp4")
        var withDolbyVision = GeneratedVideoClip()
        withDolbyVision.picture = .hlgWithDolbyVision
        try await withDolbyVision.write(to: graded)
        let camera = directory.appending(path: "camera.mp4")
        try await GeneratedVideoClip().write(to: camera)

        let reading = try await VideoAutoAdjustment.read(graded, recipe: EditRecipe(exposure: 1, quarterTurns: 1))

        #expect(reading.leftFinished)
        #expect(reading.recipe == EditRecipe(quarterTurns: 1))
        let unfinished = try await VideoAutoAdjustment.read(camera, recipe: .neutral)
        #expect(!unfinished.leftFinished && unfinished.camera != nil)

        let neutral = try await VideoAutoAdjustment.read(graded, recipe: EditRecipe(source: .neutral))
        #expect(!neutral.leftFinished)
        #expect(neutral.apple == nil && neutral.camera != nil, "camera Auto")
        #expect(neutral.recipe.source == .neutral)

        let finished = try await VideoAutoAdjustment.read(camera, recipe: EditRecipe(exposure: 1, quarterTurns: 1, source: .finished))
        #expect(finished.leftFinished)
        #expect(finished.recipe == EditRecipe(quarterTurns: 1, source: .finished))
    }

    // Validates: APP-105
    /// A camera log clip is read as it is drawn: converted to HLG (ADR 0066), so it gets camera
    /// Auto rather than Apple's SDR Auto of the flat recording.
    @Test func aLogClipIsReadConvertedAsHDR() async throws {
        let url = try await LogFootageCompositionTests.sonyClip()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let reading = try await VideoAutoAdjustment.read(url, recipe: .neutral)

        #expect(reading.apple == nil && reading.camera != nil, "camera Auto, not Apple's SDR Auto")
        #expect(reading.frames >= 1)
    }

    // Validates: APP-105
    /// An SDR clip is fitted to the median of Apple's Auto over its frames, as a photo is. The
    /// analysis blocks its thread for seconds (Vision over 48 frames, then the fit), so it runs
    /// on a queue of its own, never on the cooperative pool: on a three-core machine three such
    /// reads held every pool thread and stalled every other task (issue #47).
    @Test func anSDRClipIsFittedToApplesAutoOffTheCooperativePool() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "auto-sdr-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await AutoAdjustmentFixtures.writeClip(to: url, stops: AutoAdjustmentFixtures.underexposedStops, hlg: false, frames: 48)
        let started = Date()

        let reading = try await VideoAutoAdjustment.read(url, recipe: .neutral)

        let apple = try #require(reading.apple)
        #expect(apple.toneCurve != nil)
        #expect(reading.frames == 48)
        #expect(reading.recipe.exposure > 0.2, "exposure \(reading.recipe.exposure)")
        #expect(reading.result.deltaE < 1.5, "ΔE \(reading.result.deltaE)")
        let line = try #require(try LoggedLines.read(
            .rendering, since: started, prefix: "op=edit.auto phase=read", naming: url.path(percentEncoded: false)
        ).first)
        #expect(LoggedLines.fields(of: line)["queue"] == VideoAutoAdjustment.analysisQueueLabel, "\(line)")
    }

    // Validates: APP-105
    /// The search itself: on a smooth problem with a known minimum it lands there, in few batches.
    @Test func levenbergMarquardtFindsAKnownMinimum() {
        var batches = 0
        let outcome = LevenbergMarquardt.minimize(
            start: [0, 0],
            steps: [0.01, 0.01],
            ranges: [-10 ... 10, -10 ... 10],
            trials: 3,
            maxIterations: 30,
            central: true,
            tolerance: 1e-6
        ) { points in
            batches += 1
            return points.map { point in
                (0 ..< 21).map { index in
                    let x = Double(index) / 10
                    return Float(point[0] * x + point[1] * x * x - (1.5 * x - 0.5 * x * x))
                }
            }
        }
        #expect(abs(outcome.best[0] - 1.5) < 0.01 && abs(outcome.best[1] + 0.5) < 0.01)
        #expect(batches < 30)
    }
}
