import Accelerate
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import OSLog

/// Camera rendering planner guide (issue #37, ADR 0074)
///
/// Makes a clip's `CameraRenderingPlan` exactly as the default look's specification renders it
/// (`docs/research/2026-11-30-default-look-for-camera-hlg.md`, S2 and S5–S8):
/// 1. four frames, at 10, 35, 60 and 85 % of the clip, each read as scene luminance on the local
///    contrast stage's grid (`CameraFrameSamples`): one sample per grid texel for statistics, and
///    the texel's mean log luminance, which the tone mapper analyses;
/// 2. the scene class from the camera's own rendering and the recorded exposure (S5);
/// 3. the exposure gain by the rule asked for (S6), through `CameraExposure`;
/// 4. the p99 cap (S7);
/// 5. the local contrast strengths fitted to the iPhone's p99 and p5 at that gain, and the gain
///    lowered if the p99 still passes the cap (S8).
///
/// The local contrast gain the plan measures comes from the same Metal kernels a render runs
/// (`LocalContrast.deltas`), so a plan's statistics are those of the frames it renders.
/// Blocking: reading the frames waits on AVFoundation and the analysis on the GPU, so a plan is
/// made on a queue of its own (`queueLabel`), never on the cooperative pool.
nonisolated enum CameraRenderingPlanner {
    /// Where in the clip the planned frames are, as fractions of its duration.
    static let frameFractions = [0.10, 0.35, 0.60, 0.85]
    static let queueLabel = "net.melisma.Otos.cameraRendering.plan"

    /// The plan for the clip at `url`, whose track is `track`, read as `source` (neutral HLG, or
    /// a log encoding converted to HLG), with the exposure rule `rule`.
    @concurrent
    static func plan(url: URL, track: VideoTrackFacts, source: VideoSource, rule: CameraExposure.Rule) async throws -> CameraRenderingPlan {
        let queue = DispatchQueue(label: queueLabel, qos: .userInitiated)
        return try await withTaskExecutorPreference(queue) {
            let start = ContinuousClock.now
            let frames = try await Self.frames(url: url, track: track, source: source)
            let read = ContinuousClock.now
            let planning = try Planning(samples: frames, ev100: track.exposureValue100)
            let plan = try planning.plan(rule: rule)
            let drawn = try planning.diagnostics(of: plan)
            OtosLog.rendering.noticeOperation("cameraRendering.plan", phase: "made", fields: [
                "plan": plan.logValue,
                "analyses": "\(planning.analysed.analyses)",
                "analysisMs": "\(planning.analysed.analysisMilliseconds)",
                "statistics": "\(planning.analysed.statistics)",
                "statisticsMs": "\(planning.analysed.statisticsMilliseconds)",
                "rendered": drawn.logValue,
                "ev100": track.exposureValue100.map { String(format: "%.2f", $0) } ?? "unknown",
                "source": source.logValue,
                "frames": "\(frames.count)",
                "readMs": "\(DiagnosticsTiming.milliseconds(from: start, to: read))",
                "planMs": "\(DiagnosticsTiming.milliseconds(since: read))",
                "path": url.path(percentEncoded: false),
            ])
            return plan
        }
    }

    /// The four frames' samples. Each frame is drawn as the source says the recording is — a log
    /// clip converted to HLG — with no edit and upright as recorded (statistics do not depend on
    /// the turn).
    static func frames(url: URL, track: VideoTrackFacts, source: VideoSource) async throws -> [CameraFrameSamples] {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = false
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.dynamicRangePolicy = .matchSource
        let choice: VideoSourceChoice? = switch source {
        case let .log(encoding): .log(encoding)
        default: nil
        }
        generator.videoComposition = VideoEditComposition.make(for: track, recipe: EditRecipe(source: choice), plan: nil)
        let duration = track.duration.seconds
        let times = frameFractions.map { CMTime(seconds: duration * $0, preferredTimescale: 600) }
        let context = CIContext(options: [.cacheIntermediates: false])
        var samples: [(time: Double, frame: CameraFrameSamples)] = []
        for await result in generator.images(for: times) {
            let image = try result.image
            let scene = try CameraLook.scene(from: CIImage(cgImage: image, options: [.expandToHDR: true]))
            try samples.append((result.requestedTime.seconds, CameraFrameSamples(scene: scene, context: context)))
        }
        guard !samples.isEmpty else { throw CameraRenderingError.noFrames }
        return samples.sorted { $0.time < $1.time }.map(\.frame)
    }

    /// The pooled rendered luminance's p5, median and p99, cd/m², of `samples` drawn with `plan`:
    /// what the plan's log line reports and a test checks against the caps.
    static func statistics(samples: [CameraFrameSamples], plan: CameraRenderingPlan) throws -> (p5: Double, median: Double, p99: Double) {
        let drawn = try Planning(samples: samples, ev100: nil).stats(
            gain: plan.gain, betaDarken: plan.betaDarken, betaLift: plan.betaLift, shadows: plan.shadows, highlights: plan.highlights
        )
        return (drawn.p5, drawn.median, drawn.p99)
    }

    /// S5–S8 on `samples` and what the plan draws.
    static func diagnosed(
        samples: [CameraFrameSamples], ev100: Double?, rule: CameraExposure.Rule
    ) throws -> (plan: CameraRenderingPlan, diagnostics: CameraRenderingDiagnostics) {
        let planning = try Planning(samples: samples, ev100: ev100)
        let plan = try planning.plan(rule: rule)
        return try (plan, planning.diagnostics(of: plan))
    }

    /// S5–S8 on `samples`, with the clip's recorded EV100 (nil when it records none).
    static func plan(samples: [CameraFrameSamples], ev100: Double?, rule: CameraExposure.Rule) throws -> CameraRenderingPlan {
        let planner = try Planning(samples: samples, ev100: ev100)
        return try planner.plan(rule: rule)
    }
}

/// What a plan draws (`Planning.diagnostics`), cd/m² on a 1000 cd/m² HLG display.
nonisolated struct CameraRenderingDiagnostics: Equatable, Sendable {
    var nightWeight: Double
    var effectiveLux: Double
    var cameraMedian: Double
    var cameraP99: Double
    var p5: Double
    var median: Double
    var p99: Double
    /// The shares of the pooled samples drawn above BT.2408 reference white (203 cd/m²) and
    /// near the peak (800 cd/m²).
    var aboveWhite: Double
    var nearPeak: Double

    var logValue: String {
        String(
            format: "night=%.2f lux=%.1f camera=%.2f/%.0f p5=%.2f median=%.1f p99=%.0f aboveWhite=%.1f%% nearPeak=%.1f%%",
            nightWeight, effectiveLux, cameraMedian, cameraP99, p5, median, p99, aboveWhite * 100, nearPeak * 100
        )
    }
}

nonisolated enum CameraRenderingError: Error, Equatable {
    case noFrames
}

/// One frame's planning samples on the local contrast stage's grid (S2): row-major, one value per
/// grid texel.
nonisolated struct CameraFrameSamples: Sendable {
    let grid: LocalContrast.Grid
    /// Scene luminance (BT.2020 Y of the look's working space) at the texel footprint's first
    /// pixel, as the specification samples every fourth pixel of a 4K frame.
    let luminance: [Float]
    /// The mean over the texel's footprint of log2 luminance clamped to the stage's domain, as the
    /// domain's 0…1 value: what the tone mapper's analysis reads.
    let logDomain: [Float]

    init(grid: LocalContrast.Grid, luminance: [Float], logDomain: [Float]) {
        self.grid = grid
        self.luminance = luminance
        self.logDomain = logDomain
    }

    /// The samples of a frame in the look's scene light (`CameraLook.scene`). A frame longer than
    /// the analysis reads is scaled down first, as a render's analysis scales it.
    init(scene: CIImage, context: CIContext) throws {
        var source = scene
        let extent = scene.extent.integral
        let scale = LocalContrast.analysisInputLongEdge / max(extent.width, extent.height)
        if scale < 1 {
            let filter = CIFilter.lanczosScaleTransform()
            filter.inputImage = scene.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            filter.scale = Float(scale)
            filter.aspectRatio = 1
            source = (filter.outputImage ?? scene).cropped(to: CGRect(
                x: 0, y: 0, width: (extent.width * scale).rounded(.down), height: max(1, (extent.height * scale).rounded(.down))
            ))
        }
        let bounds = source.extent.integral
        let width = Int(bounds.width), height = Int(bounds.height)
        guard width > 0, height > 0 else { throw CameraRenderingError.noFrames }
        let luma = CameraLook.luma
        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = source
        let row = CIVector(x: luma.x, y: luma.y, z: luma.z, w: 0)
        matrix.rVector = row
        matrix.gVector = row
        matrix.bVector = row
        var y = [Float](repeating: 0, count: width * height)
        y.withUnsafeMutableBytes { buffer in
            context.render(
                matrix.outputImage ?? source, toBitmap: buffer.baseAddress!, rowBytes: width * 4,
                bounds: bounds, format: .Rf, colorSpace: nil
            )
        }
        // The bitmap's first row is the picture's top, as is the grid's (a Metal texture's).
        // Vectorized (Accelerate),
        // so a 4K frame's eight million pixels cost milliseconds whatever the build's optimization.
        let grid = LocalContrast.grid(for: CGSize(width: width, height: height))
        let footprintX = Double(width) / Double(grid.width), footprintY = Double(height) / Double(grid.height)
        let logMin = Double(CameraRendering.logMin), logRange = Double(CameraRendering.logRange)
        let clamped = vDSP.threshold(y, to: 1e-12, with: .clampToThreshold)
        let logs = vDSP.clip(vForce.log2(clamped), to: Float(logMin) ... Float(logMin + logRange))
        let columns0 = (0 ..< grid.width).map { min(Int(Double($0) * footprintX), width - 1) }
        let columns1 = (0 ..< grid.width).map { qx in
            min(max(Int((Double(qx + 1) * footprintX).rounded(.up)), columns0[qx] + 1), width)
        }
        let spans = zip(columns0, columns1).map { Double($1 - $0) }
        var luminance = [Float]()
        var logDomain = [Float]()
        luminance.reserveCapacity(grid.width * grid.height)
        logDomain.reserveCapacity(grid.width * grid.height)
        var rowSum = [Double](repeating: 0, count: width + 1)
        for qy in 0 ..< grid.height {
            let y0 = min(Int(Double(qy) * footprintY), height - 1)
            let y1 = min(max(Int((Double(qy + 1) * footprintY).rounded(.up)), y0 + 1), height)
            // rowSum[0] is 0 and rowSum[k + 1] the sum of the footprint's rows at column k.
            var summed = [Double](repeating: 0, count: width)
            for row in y0 ..< y1 {
                let base = row * width
                summed = vDSP.add(summed, vDSP.floatToDouble(logs[base ..< base + width]))
            }
            rowSum.withUnsafeMutableBufferPointer { prefix in
                summed.withUnsafeBufferPointer { values in
                    // C[0] = 0 and C[n] = C[n − 1] + A[n]: run over 0 followed by the row.
                    var shifted = [0.0] + Array(values)
                    shifted.withUnsafeMutableBufferPointer { input in
                        var one = 1.0
                        vDSP_vrsumD(input.baseAddress!, 1, &one, prefix.baseAddress!, 1, vDSP_Length(width + 1))
                    }
                }
            }
            let sums = vDSP.subtract(columns1.map { rowSum[$0] }, columns0.map { rowSum[$0] })
            let means = vDSP.divide(sums, vDSP.multiply(Double(y1 - y0), spans))
            logDomain += vDSP.doubleToFloat(vDSP.multiply(1 / logRange, vDSP.add(-logMin, means)))
            let firstRow = y0 * width
            luminance += columns0.map { y[firstRow + $0] }
        }
        self.init(grid: grid, luminance: luminance, logDomain: logDomain)
    }
}

/// S5–S8 over one clip's pooled samples. Every pass over the samples is vectorized
/// (Accelerate): a plan reads about two million of them some fifty times.
private nonisolated struct Planning {
    let frames: [CameraFrameSamples]
    let ev100: Double?
    /// Every frame's luminance samples, pooled frame after frame, and sorted ascending.
    let pooled: [Float]
    let sorted: [Float]
    /// log2 of each pooled sample (clamped above zero), and its headroom: the stops a lift may
    /// take it before the peak.
    let log2Pooled: [Float]
    let headroom: [Float]
    /// The raw local contrast gain at each strength asked for, pooled as `pooled` is, and each
    /// sample's region level: analysed once each, during one plan.
    let analysed = Analysed()

    final class Analysed {
        var deltas: [Double: [Float]] = [:]
        var regions: [Float] = []
        /// What the plan cost: the strengths analysed and the statistics drawn, with their time.
        var analyses = 0
        var analysisMilliseconds = 0
        var statistics = 0
        var statisticsMilliseconds = 0
    }

    init(samples: [CameraFrameSamples], ev100: Double?) throws {
        guard !samples.isEmpty else { throw CameraRenderingError.noFrames }
        frames = samples
        self.ev100 = ev100
        pooled = samples.flatMap(\.luminance)
        var ascending = pooled
        vDSP.sort(&ascending, sortOrder: .ascending)
        sorted = ascending
        log2Pooled = vForce.log2(vDSP.threshold(pooled, to: 1e-12, with: .clampToThreshold))
        // max(log2(white / y), 0)
        headroom = vDSP.threshold(vDSP.add(Float(log2(CameraLook.white)), vDSP.negative(log2Pooled)), to: 0, with: .clampToThreshold)
    }

    /// Linear-interpolated order statistic `q` (NumPy's default) of `f` over ascending samples,
    /// for `f` non-decreasing: the order of f(x) is the order of x.
    static func percentile(_ sorted: [Float], _ q: Double, _ f: (Double) -> Double) -> Double {
        let position = q * Double(sorted.count - 1)
        let low = Int(position.rounded(.down))
        let high = min(low + 1, sorted.count - 1)
        let a = f(Double(sorted[low])), b = f(Double(sorted[high]))
        return a + (b - a) * (position - Double(low))
    }

    /// The histogram's bins over log2 of a lifted sample: 2¹⁶ bins over 36 stops, each about
    /// 0.0005 stops wide, so an order statistic read from it is off by less than that.
    static let histogramBins = 65536
    static let histogramLog2 = Float(-30) ... Float(6)

    /// Order statistics `qs` of `values`' log2s (`log2Values`), as `percentile` reads them,
    /// from a histogram: within a bin, its samples are taken as evenly spread.
    static func percentiles(log2Values: [Float], _ qs: [Double]) -> [Double] {
        var histogram = [vImagePixelCount](repeating: 0, count: histogramBins)
        let range = histogramLog2
        let clipped = vDSP.clip(log2Values, to: range)
        clipped.withUnsafeBufferPointer { values in
            var buffer = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: values.baseAddress!), height: 1,
                width: vImagePixelCount(values.count), rowBytes: values.count * MemoryLayout<Float>.size
            )
            _ = histogram.withUnsafeMutableBufferPointer { bins in
                vImageHistogramCalculation_PlanarF(
                    &buffer, bins.baseAddress!, UInt32(histogramBins), range.lowerBound, range.upperBound, vImage_Flags(kvImageNoFlags)
                )
            }
        }
        let width = Double(range.upperBound - range.lowerBound) / Double(histogramBins)
        let count = log2Values.count
        /// The log2 at order k (0-based).
        func value(at ranks: [Int]) -> [Double] {
            var results = [Double](repeating: Double(range.upperBound), count: ranks.count)
            var seen = 0
            var next = 0
            let order = ranks.indices.sorted { ranks[$0] < ranks[$1] }
            for bin in 0 ..< histogramBins where histogram[bin] > 0 {
                let inBin = Int(histogram[bin])
                while next < order.count, ranks[order[next]] < seen + inBin {
                    let within = (Double(ranks[order[next]] - seen) + 0.5) / Double(inBin)
                    results[order[next]] = Double(range.lowerBound) + (Double(bin) + within) * width
                    next += 1
                }
                seen += inBin
                if next == order.count {
                    break
                }
            }
            return results
        }
        var ranks: [Int] = []
        for q in qs {
            let position = q * Double(count - 1)
            let low = Int(position.rounded(.down))
            ranks += [low, min(low + 1, count - 1)]
        }
        let logs = value(at: ranks)
        return qs.indices.map { index in
            let position = qs[index] * Double(count - 1)
            let a = pow(2, logs[2 * index]), b = pow(2, logs[2 * index + 1])
            return a + (b - a) * (position - position.rounded(.down))
        }
    }

    /// Bisects log2 G on [−8, 10] with 24 halvings for `f` increasing in G, and returns 2^midpoint.
    static func solve(_ goal: Double, _ f: (Double) -> Double) -> Double {
        var low = -8.0, high = 10.0
        for _ in 0 ..< 24 {
            let middle = (low + high) / 2
            if f(pow(2, middle)) < goal {
                low = middle
            } else {
                high = middle
            }
        }
        return pow(2, (low + high) / 2)
    }

    /// Seven halvings from `low` to `high`, rounded to four places: the largest tested value
    /// `ok` accepts (S8's `bisect`).
    static func bisect(from low: Double, to high: Double, _ ok: (Double) -> Bool) -> Double {
        var low = low, high = high
        for _ in 0 ..< 7 {
            let middle = ((low + high) / 2 * 10000).rounded() / 10000
            if ok(middle) {
                low = middle
            } else {
                high = middle
            }
        }
        return low
    }

    static func displayed(_ curve: CameraCurve) -> (Double) -> Double {
        { CameraLook.nits(curve($0)) }
    }

    /// The look's curve at `curve`'s gain for samples given as log2 of working-space values:
    /// `CameraCurve.callAsFunction`, vectorized.
    static func curved(log2Values: [Float], _ curve: CameraCurve) -> [Float] {
        let offset = Float(log2(curve.gain / CameraLook.grey))
        let stops = vDSP.multiply(Float(CameraLook.slope), vDSP.minimum(vDSP.add(offset, log2Values), [Float](
            repeating: Float(curve.whiteStops), count: log2Values.count
        )))
        // sx / (1 + max(sx, 0) / U′): the shoulder only above grey.
        let denominator = vDSP.add(1, vDSP.multiply(Float(curve.inverseShoulder), vDSP.threshold(stops, to: 0, with: .clampToThreshold)))
        let shaped = vDSP.multiply(Float(curve.toeGrey), vForce.exp2(vDSP.divide(stops, denominator)))
        // v² / (v + toe)
        return vDSP.divide(vDSP.multiply(shaped, shaped), vDSP.add(Float(CameraLook.toe), shaped))
    }

    func plan(rule asked: CameraExposure.Rule) throws -> CameraRenderingPlan {
        // A clip that records no exposure has no absolute scene luminance for the scene key:
        // the bounded lift, which reads only the clip's own rendering, places it (ADR 0074).
        let rule: CameraExposure.Rule = ev100 == nil ? .boundedLift : asked

        // S5: the camera's own rendering.
        let cameraMedian = Self.percentile(sorted, 0.5, CameraLook.nits)
        let cameraP95 = Self.percentile(sorted, 0.95, CameraLook.nits)
        let cameraP99 = Self.percentile(sorted, 0.99, CameraLook.nits)
        let span = cameraMedian > 0 ? log2(cameraP99 / cameraMedian) : 0
        let scene = CameraExposure.scene(ev100: ev100, cameraMedian: cameraMedian, span: span)
        let clipLevel = Float(CameraLook.white * HLG.inverseOETF(0.99))
        let clipped = Double(pooled.count(where: { $0 >= clipLevel })) / Double(pooled.count) >= 0.01

        // S6: the exposure. A night-like clip is never drawn darker than the camera drew it:
        // neither its exposure nor its median goes under the camera's (round 5).
        var gain = exposure(rule: rule, scene: scene)
        if scene.isNightLike {
            gain = max(gain, 1)
        }

        // S7: the caps, p99 and p95.
        let cap = CameraExposure.p99Cap(effectiveLux: scene.effectiveLux, cameraP99: cameraP99, cameraClipped: clipped)
        let cap95 = CameraExposure.p95Cap(effectiveLux: scene.effectiveLux, cameraP95: cameraP95, cameraClipped: clipped)

        // S8: the local contrast fit at that gain. The darkening half brings p99 and p95 under
        // their caps: a bright region the exposure lifts toward the peak, such as a sky, is
        // compressed against its surroundings instead of flattened on the shoulder (round 5).
        let baseline = try stats(gain: gain, betaDarken: 1, betaLift: 1, shadows: 1, highlights: 0)
        let p99Goal = scene.isNightLike ? max(cap, baseline.p99) : cap
        let p95Goal = scene.isNightLike ? max(cap95, baseline.p95) : cap95
        func withinCaps(_ drawn: Drawn) -> Bool {
            drawn.p99 <= p99Goal && drawn.p95 <= p95Goal
        }
        let p5Low = baseline.median / pow(2, 5.8), p5High = baseline.median / pow(2, 4.5)

        var highlights = 0.0, betaDarken = 1.0
        if !withinCaps(baseline) {
            highlights = 1
            if try !withinCaps(stats(gain: gain, betaDarken: 0.15, betaLift: 1, shadows: 0, highlights: 1)) {
                betaDarken = 0.15
            } else {
                betaDarken = try bisect { try withinCaps(stats(gain: gain, betaDarken: $0, betaLift: 1, shadows: 0, highlights: 1)) }
            }
        }
        keepDeltas([betaDarken])

        var betaLift = betaDarken, shadows = 1.0
        if !scene.isNightLike {
            let q = try stats(gain: gain, betaDarken: betaDarken, betaLift: betaLift, shadows: 1, highlights: highlights).p5
            if q < p5Low {
                if try stats(gain: gain, betaDarken: betaDarken, betaLift: 0.15, shadows: 1, highlights: highlights).p5 < p5Low {
                    betaLift = 0.15
                } else {
                    betaLift = try bisect {
                        try stats(gain: gain, betaDarken: betaDarken, betaLift: $0, shadows: 1, highlights: highlights).p5 >= p5Low
                    }
                }
            } else if q > p5High, betaLift < 1 {
                if try stats(gain: gain, betaDarken: betaDarken, betaLift: betaLift, shadows: -1, highlights: highlights).p5 > p5High {
                    shadows = -1
                } else {
                    let lift = betaLift
                    shadows = try bisect(from: -1, to: 1) {
                        try stats(gain: gain, betaDarken: betaDarken, betaLift: lift, shadows: $0, highlights: highlights).p5 <= p5High
                    }
                }
            }
        }
        keepDeltas([betaDarken, betaLift])

        // Lowering the exposure, against the cap; never, for a night-like clip, under the
        // gain that draws its median as the camera did.
        var floor = 0.0
        if scene.isNightLike {
            floor = try max(1, solveOrThrow(cameraMedian) { candidate in
                try stats(gain: candidate, betaDarken: betaDarken, betaLift: betaLift, shadows: shadows, highlights: highlights).median
            })
            gain = max(gain, floor)
        }
        if try stats(gain: gain, betaDarken: betaDarken, betaLift: betaLift, shadows: shadows, highlights: highlights).p99 > cap {
            let lowered = try solveOrThrow(cap) { candidate in
                try stats(gain: candidate, betaDarken: betaDarken, betaLift: betaLift, shadows: shadows, highlights: highlights).p99
            }
            gain = max(lowered, floor)
        }
        return CameraRenderingPlan(
            rule: rule, gain: gain, betaDarken: betaDarken, betaLift: betaLift, shadows: shadows, highlights: highlights
        )
    }

    /// `solve` for a statistic that may throw.
    func solveOrThrow(_ goal: Double, _ f: (Double) throws -> Double) throws -> Double {
        var failure: (any Error)?
        let value = Self.solve(goal) { candidate in
            do {
                return try f(candidate)
            } catch {
                failure = error
                return .infinity
            }
        }
        if let failure {
            throw failure
        }
        return value
    }

    /// What a plan draws, for its log line and the rounds that judge it: the scene class it read,
    /// the camera's own rendering, and the plan's rendered statistics.
    func diagnostics(of plan: CameraRenderingPlan) throws -> CameraRenderingDiagnostics {
        let cameraMedian = Self.percentile(sorted, 0.5, CameraLook.nits)
        let cameraP99 = Self.percentile(sorted, 0.99, CameraLook.nits)
        let span = cameraMedian > 0 ? log2(cameraP99 / cameraMedian) : 0
        let scene = CameraExposure.scene(ev100: ev100, cameraMedian: cameraMedian, span: span)
        let drawn = try stats(
            gain: plan.gain, betaDarken: plan.betaDarken, betaLift: plan.betaLift, shadows: plan.shadows, highlights: plan.highlights
        )
        func share(_ nits: Double) throws -> Double {
            try self.share(
                above: nits, gain: plan.gain, betaDarken: plan.betaDarken, betaLift: plan.betaLift,
                shadows: plan.shadows, highlights: plan.highlights
            )
        }
        return try CameraRenderingDiagnostics(
            nightWeight: scene.nightWeight, effectiveLux: scene.effectiveLux,
            cameraMedian: cameraMedian, cameraP99: cameraP99,
            p5: drawn.p5, median: drawn.median, p99: drawn.p99,
            aboveWhite: share(CameraRendering.referenceWhiteNits), nearPeak: share(CameraRendering.nearPeakNits)
        )
    }

    /// S6: the gain by `rule`.
    func exposure(rule: CameraExposure.Rule, scene: CameraExposure.SceneClass) -> Double {
        switch rule {
        case .boundedLift:
            let medianGain = Self.solve(scene.medianTarget) { Self.percentile(sorted, 0.5, Self.displayed(CameraCurve(gain: $0))) }
            return CameraExposure.boundedLift(medianGain: medianGain)
        case .sceneKey:
            let luminance: Double
            if let ev100 {
                // At the scene's effective light (S5): a room is read as if lit at no less than
                // 30 lux, as round 3's median target reads it; a night exterior at its own light.
                let lit = scene.effectiveLux / CameraExposure.illuminance(ev100: ev100)
                let metered = CameraExposure.meteredLuminance(ev100: ev100) * lit / CameraLook.grey
                // exp(mean ln(max(metered · y, 10⁻⁶)))
                let scaled = vDSP.threshold(vDSP.multiply(Float(metered), pooled), to: 1e-6, with: .clampToThreshold)
                luminance = exp(Double(vDSP.mean(vForce.log(scaled))))
            } else {
                luminance = CameraExposure.unknownLux
            }
            let target = CameraExposure.sceneKeyTarget(luminance: luminance)
            let lnPeakWhite = Float(log(1000.0) - 1.2 * log(CameraLook.white))
            return Self.solve(target) { candidate in
                // ln nits = ln 1000 + 1.2 · ln(level / white), at least ln 10⁻⁴.
                let levels = vDSP.threshold(Self.curved(log2Values: log2Pooled, CameraCurve(gain: candidate)), to: 1e-30, with: .clampToThreshold)
                let lnNits = vDSP.threshold(vDSP.add(lnPeakWhite, vDSP.multiply(1.2, vForce.log(levels))), to: Float(log(1e-4)), with: .clampToThreshold)
                return exp(Double(vDSP.mean(lnNits)))
            }
        }
    }

    /// The pooled rendered luminance's p5, median and p99 with local contrast at these settings
    /// (S8's `stats`): L = nits(Curve_G(Y · 2^g)).
    func stats(
        gain: Double, betaDarken: Double, betaLift: Double, shadows: Double, highlights: Double
    ) throws -> Drawn {
        let log2Lifted = try lifted(gain: gain, betaDarken: betaDarken, betaLift: betaLift, shadows: shadows, highlights: highlights)
        let values = Self.percentiles(log2Values: log2Lifted, [0.05, 0.5, 0.95, 0.99])
        let displayed = Self.displayed(CameraCurve(gain: gain))
        return Drawn(p5: displayed(values[0]), median: displayed(values[1]), p95: displayed(values[2]), p99: displayed(values[3]))
    }

    /// The pooled rendered luminance's order statistics a plan reads, cd/m².
    struct Drawn {
        let p5: Double
        let median: Double
        let p95: Double
        let p99: Double
    }

    /// The share of the pooled samples drawn brighter than `nits` cd/m² with these settings.
    func share(above nits: Double, gain: Double, betaDarken: Double, betaLift: Double, shadows: Double, highlights: Double) throws -> Double {
        let log2Lifted = try lifted(gain: gain, betaDarken: betaDarken, betaLift: betaLift, shadows: shadows, highlights: highlights)
        let curve = CameraCurve(gain: gain)
        // The lifted scene value the curve draws at `nits`: the curve rises, so bisect its log2.
        var low = -40.0, high = 8.0
        for _ in 0 ..< 48 {
            let middle = (low + high) / 2
            if CameraLook.nits(curve(pow(2, middle))) < nits {
                low = middle
            } else {
                high = middle
            }
        }
        // +1 at or above the threshold, −1 below: the count above is (sum + n) / 2.
        let signs = vDSP.threshold(vDSP.add(Float(-high), log2Lifted), to: 0, with: .signedConstant(1))
        return (Double(vDSP.sum(signs)) + Double(signs.count)) / 2 / Double(signs.count)
    }

    /// log2 of each pooled sample after local contrast at these settings (S8's `stats`).
    func lifted(
        gain: Double, betaDarken: Double, betaLift: Double, shadows: Double, highlights: Double
    ) throws -> [Float] {
        let lift = try deltas(at: betaLift)
        let darken = try deltas(at: betaDarken)
        let start = ContinuousClock.now
        defer {
            analysed.statistics += 1
            analysed.statisticsMilliseconds += DiagnosticsTiming.milliseconds(since: start)
        }
        let curve = CameraCurve(gain: gain)
        var g = [Float](repeating: 0, count: pooled.count)
        if let lift, shadows != 0 {
            // The black guard: smoothstep(−13, −10) of the region's display stops under the peak.
            let levels = vDSP.threshold(Self.curved(log2Values: analysed.regions, curve), to: 1e-30, with: .clampToThreshold)
            let stops = vDSP.multiply(Float(1.2), vDSP.add(Float(-log2(CameraLook.white)), vForce.log2(levels)))
            let t = vDSP.clip(vDSP.multiply(Float(1.0 / 3), vDSP.add(13, stops)), to: 0 ... 1)
            let guardValues = vDSP.multiply(vDSP.multiply(t, t), vDSP.add(3, vDSP.multiply(-2, t)))
            let lifting = vDSP.multiply(vDSP.threshold(lift, to: 0, with: .clampToThreshold), guardValues)
            g = vDSP.add(multiplication: (lifting, Float(shadows)), g)
        }
        if let darken, highlights != 0 {
            let darkening = vDSP.negative(vDSP.threshold(vDSP.negative(darken), to: 0, with: .clampToThreshold))
            g = vDSP.add(multiplication: (darkening, Float(highlights)), g)
        }
        // A lift is compressed into the headroom: g · h / (g + h + 10⁻⁶) for g > 0.
        let up = vDSP.threshold(g, to: 0, with: .clampToThreshold)
        let down = vDSP.subtract(g, up)
        let compressed = vDSP.divide(vDSP.multiply(up, headroom), vDSP.add(1e-6, vDSP.add(up, headroom)))
        return vDSP.add(log2Pooled, vDSP.add(compressed, down))
    }

    /// The raw gain at strength `beta`, pooled, analysed once; nil at 1, which is no gain.
    func deltas(at beta: Double) throws -> [Float]? {
        guard beta < 1 else { return nil }
        if let known = analysed.deltas[beta] {
            return known
        }
        let start = ContinuousClock.now
        defer {
            analysed.analyses += 1
            analysed.analysisMilliseconds += DiagnosticsTiming.milliseconds(since: start)
        }
        let setting = CameraRendering.localContrast(gain: 1, betaDarken: beta, betaLift: beta, shadows: 0, highlights: 0)
        var pooledDeltas: [Float] = []
        var pooledRegions: [Float] = []
        for frame in frames {
            let read = try LocalContrastAnalysis.deltas(guide: frame.logDomain, grid: frame.grid, setting: setting, betas: [Float(beta)])
            pooledDeltas += read.deltas[0]
            pooledRegions += read.region
        }
        if analysed.regions.isEmpty {
            analysed.regions = pooledRegions
        }
        analysed.deltas[beta] = pooledDeltas
        return pooledDeltas
    }

    /// Lets go of every strength's gain but `kept`'s.
    func keepDeltas(_ kept: [Double]) {
        analysed.deltas = analysed.deltas.filter { kept.contains($0.key) }
    }

    func bisect(_ ok: (Double) throws -> Bool) throws -> Double {
        var failure: (any Error)?
        let value = Self.bisect(from: 0.15, to: 1) { candidate in
            do {
                return try ok(candidate)
            } catch {
                failure = error
                return false
            }
        }
        if let failure {
            throw failure
        }
        return value
    }

    func bisect(from low: Double, to high: Double, _ ok: (Double) throws -> Bool) throws -> Double {
        var failure: (any Error)?
        let value = Self.bisect(from: low, to: high) { candidate in
            do {
                return try ok(candidate)
            } catch {
                failure = error
                return false
            }
        }
        if let failure {
            throw failure
        }
        return value
    }
}

/// The plans made in this process, one per clip file, source and rule (ADR 0074). A plan takes
/// seconds — four frames read and some forty local contrast analyses — and every surface that
/// draws the clip needs it before its first frame (the player's composition is built at once for
/// each change of the edit), so each is made once and kept, and asks for one being made join it.
/// A changed file (its size or modification date) is a new key. Measured in
/// `docs/research/2026-12-01-camera-rendering-stage.md`.
actor CameraRenderingPlans {
    static let shared = CameraRenderingPlans()

    struct Key: Hashable {
        let path: String
        let size: Int64?
        let modified: Date?
        let source: String
        let rule: CameraExposure.Rule
    }

    private var made: [Key: CameraRenderingPlan] = [:]
    private var making: [Key: Task<CameraRenderingPlan, any Error>] = [:]

    func plan(url: URL, track: VideoTrackFacts, source: VideoSource, rule: CameraExposure.Rule) async throws -> CameraRenderingPlan {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        let key = Key(
            path: url.path(percentEncoded: false),
            size: (attributes?[.size] as? NSNumber)?.int64Value,
            modified: attributes?[.modificationDate] as? Date,
            source: source.logValue,
            rule: rule
        )
        if let plan = made[key] {
            return plan
        }
        let task = making[key] ?? Task {
            try await CameraRenderingPlanner.plan(url: url, track: track, source: source, rule: rule)
        }
        making[key] = task
        do {
            let plan = try await task.value
            made[key] = plan
            making[key] = nil
            return plan
        } catch {
            making[key] = nil
            throw error
        }
    }
}
