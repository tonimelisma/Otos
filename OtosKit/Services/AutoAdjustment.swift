import Accelerate
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Auto adjustment guide
///
/// Auto (ADR 0068) sets every adjustment except straighten and crop from the picture itself.
/// For a photo or an SDR video, the look it aims for is Apple's own: the filters
/// `CIImage.autoAdjustmentFilters` returns (`AppleAuto`), which, applied as Apple returns them,
/// were judged best against hand-written rules on the reference library. Those filters are not
/// Otos's adjustments, so `AutoAdjustmentFit` finds the slider values with which Otos's own chain
/// (`ImageRenderer.applying`, and a RAW's own development) reproduces Apple's result, measured as
/// mean CIELAB ΔE over the picture. An HDR video aims instead at iPhone HDR video's luminance
/// (`HDRMatch`), measured as ΔE_ITP.
///
/// The fit is a Levenberg–Marquardt search, reweighted so it minimizes the mean difference, on a
/// small rendering (`fitLongEdge`) of a picture developed once. A render's fixed cost, not its
/// pixels, is most of a small candidate's, so each iteration's candidates are rendered together
/// in one image. A RAW's exposure and white balance act in its pipeline: the search first moves
/// them as a still's on the as-shot development, then continues with every candidate developed,
/// measuring how exposure and white balance change the development once, and last refines the
/// sliders after development on the final development (see `fitRAW`).
nonisolated enum AutoAdjustment {
    /// The long edge Apple's Auto reads the picture at: the size it was judged at.
    static let analysisLongEdge = 512.0
    /// The long edge the sliders are fitted at.
    static let fitLongEdge = 128.0
}

/// Apple's Auto for one picture: the filters `CIImage.autoAdjustmentFilters` returns (red-eye
/// left out), as values, applied in the order Apple returns them.
nonisolated struct AppleAuto: Equatable, Sendable {
    /// `CIFaceBalance`: the skin color it found, in YIQ, moved toward a reference skin tone.
    struct FaceBalance: Equatable, Sendable {
        var origI: Double
        var origQ: Double
        var strength: Double
        var warmth: Double
    }

    var faceBalance: FaceBalance?
    /// `CIVibrance`'s amount.
    var vibrance: Double?
    /// `CIToneCurve`'s five points, Apple's own x and y.
    var toneCurve: [CGPoint]?
    /// `CIHighlightShadowAdjust`'s shadow and highlight amounts.
    var shadowAmount: Double?
    var highlightAmount: Double?

    /// No filter: Apple would leave the picture as it is.
    static let none = AppleAuto()

    init(faceBalance: FaceBalance? = nil, vibrance: Double? = nil, toneCurve: [CGPoint]? = nil, shadowAmount: Double? = nil, highlightAmount: Double? = nil) {
        self.faceBalance = faceBalance
        self.vibrance = vibrance
        self.toneCurve = toneCurve
        self.shadowAmount = shadowAmount
        self.highlightAmount = highlightAmount
    }

    /// Apple's Auto for `image`, which should be a rendered bitmap: Apple renders what it is
    /// given, and a RAW filter's output would be developed again (seconds, measured).
    init(reading image: CIImage) {
        self.init()
        for filter in image.autoAdjustmentFilters(options: [.redEye: false]) {
            func number(_ key: String) -> Double? {
                (filter.value(forKey: key) as? NSNumber)?.doubleValue
            }
            switch filter.name {
            case "CIFaceBalance":
                faceBalance = FaceBalance(
                    origI: number("inputOrigI") ?? 0,
                    origQ: number("inputOrigQ") ?? 0,
                    strength: number("inputStrength") ?? 1,
                    warmth: number("inputWarmth") ?? 0.5
                )
            case "CIVibrance":
                vibrance = number("inputAmount")
            case "CIToneCurve":
                let points = (0 ... 4).compactMap { filter.value(forKey: "inputPoint\($0)") as? CIVector }
                toneCurve = points.count == 5 ? points.map { CGPoint(x: $0.x, y: $0.y) } : nil
            case "CIHighlightShadowAdjust":
                shadowAmount = number("inputShadowAmount")
                highlightAmount = number("inputHighlightAmount")
            default:
                // A filter this version does not know is left out: Otos reproduces what it
                // can name.
                continue
            }
        }
    }

    /// Apple's Auto for `picture` as Auto (ADR 0068) and a RAW's default look (ADR 0073) read it:
    /// scaled to `AutoAdjustment.analysisLongEdge`, rendered once into memory, then read.
    static func read(_ picture: CIImage, context: CIContext) -> AppleAuto {
        let fit = AutoAdjustmentFit(context: context)
        return AppleAuto(reading: fit.cached(fit.scaled(picture, to: AutoAdjustment.analysisLongEdge)))
    }

    /// Apple's Auto applied to `image`, in Apple's order: face balance, vibrance, tone curve,
    /// then shadows and highlights.
    func applied(to image: CIImage) -> CIImage {
        var output = image
        if let faceBalance, let filter = CIFilter(name: "CIFaceBalance") {
            filter.setValue(output, forKey: kCIInputImageKey)
            filter.setValue(faceBalance.origI, forKey: "inputOrigI")
            filter.setValue(faceBalance.origQ, forKey: "inputOrigQ")
            filter.setValue(faceBalance.strength, forKey: "inputStrength")
            filter.setValue(faceBalance.warmth, forKey: "inputWarmth")
            output = filter.outputImage ?? output
        }
        if let vibrance {
            let filter = CIFilter.vibrance()
            filter.inputImage = output
            filter.amount = Float(vibrance)
            output = filter.outputImage ?? output
        }
        if let toneCurve, toneCurve.count == 5 {
            let filter = CIFilter.toneCurve()
            filter.inputImage = output
            filter.point0 = toneCurve[0]
            filter.point1 = toneCurve[1]
            filter.point2 = toneCurve[2]
            filter.point3 = toneCurve[3]
            filter.point4 = toneCurve[4]
            filter.setValue(true, forKey: "inputExtrapolate")
            output = filter.outputImage ?? output
        }
        if shadowAmount != nil || highlightAmount != nil {
            let filter = CIFilter.highlightShadowAdjust()
            filter.inputImage = output
            filter.shadowAmount = Float(shadowAmount ?? 0)
            filter.highlightAmount = Float(highlightAmount ?? 1)
            output = filter.outputImage ?? output
        }
        return output
    }

    /// One Auto for many pictures, a video's sampled frames: a filter Apple used on at least
    /// half of them, each input the median of the pictures that used it.
    static func median(_ readings: [AppleAuto]) -> AppleAuto {
        func kept<T>(_ values: [T]) -> [T]? {
            values.count * 2 >= readings.count && !values.isEmpty ? values : nil
        }
        var result = AppleAuto()
        if let faces = kept(readings.compactMap(\.faceBalance)) {
            result.faceBalance = FaceBalance(
                origI: middle(faces.map(\.origI)),
                origQ: middle(faces.map(\.origQ)),
                strength: middle(faces.map(\.strength)),
                warmth: middle(faces.map(\.warmth))
            )
        }
        result.vibrance = kept(readings.compactMap(\.vibrance)).map(middle)
        if let curves = kept(readings.compactMap(\.toneCurve)) {
            result.toneCurve = (0 ..< 5).map { index in
                CGPoint(x: middle(curves.map { $0[index].x }), y: middle(curves.map { $0[index].y }))
            }
        }
        result.shadowAmount = kept(readings.compactMap(\.shadowAmount)).map(middle)
        result.highlightAmount = kept(readings.compactMap(\.highlightAmount)).map(middle)
        return result
    }

    static func middle(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let half = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[half] : (sorted[half - 1] + sorted[half]) / 2
    }
}

extension EditRecipe {
    /// What Auto starts from: this recipe's geometry and trim, the override of what a video's
    /// recording is (below every adjustment, ADR 0071), and no adjustment. Auto sets every
    /// adjustment but straighten and crop, so it gives the same result whatever was set before;
    /// an adjustment Apple's Auto has no part in (Detail, Effects, Optics) is left at its default.
    nonisolated var autoBase: EditRecipe {
        EditRecipe(
            quarterTurns: quarterTurns,
            flipHorizontal: flipHorizontal,
            flipVertical: flipVertical,
            straighten: straighten,
            crop: crop,
            trimStart: trimStart,
            trimEnd: trimEnd,
            source: source,
            defaultLook: defaultLook
        )
    }
}

/// One Auto read for the edit pane: the fit, what it was fitted to, and what it cost.
nonisolated struct AutoAdjustmentReading: Equatable, Sendable {
    var result: AutoAdjustmentResult
    /// Apple's Auto for a photo or an SDR video; nil for an HDR video, fitted to `HDRMatch`.
    var apple: AppleAuto?
    /// Frames read, for a video.
    var frames: Int = 1
    /// Reading the picture and Apple's Auto (a video's frames and their profiles).
    var analysis: Duration
    var fit: Duration
    /// A video whose source is Finished (ADR 0071): Auto left its tones alone.
    var leftFinished = false

    var recipe: EditRecipe {
        result.recipe
    }

    /// The `op=edit.auto` fields: durations, frames, the values chosen and the fit's error.
    var logFields: [String: String] {
        let recipe = result.recipe
        return [
            "analysisMs": "\(DiagnosticsTiming.milliseconds(analysis))",
            "fitMs": "\(DiagnosticsTiming.milliseconds(fit))",
            "frames": "\(frames)",
            "renders": "\(result.renders)",
            "developments": "\(result.developments)",
            "deltaE": String(format: "%.2f", result.deltaE),
            "stages": result.stages.map { String(format: "%.2f", $0) }.joined(separator: ","),
            "apple": leftFinished ? "none" : apple?.logValue ?? "hdrMatch",
            "rule": leftFinished ? "finished" : "fit",
            "values": [
                String(format: "exposure=%.2f", recipe.exposure),
                "temperature=\(recipe.temperature.map { String(format: "%.0f", $0) } ?? "asShot")",
                "tint=\(recipe.tint.map { String(format: "%.0f", $0) } ?? "asShot")",
                String(format: "contrast=%.0f", recipe.contrast),
                String(format: "highlights=%.0f", recipe.highlights),
                String(format: "shadows=%.0f", recipe.shadows),
                String(format: "vibrance=%.0f", recipe.vibrance),
                String(format: "saturation=%.0f", recipe.saturation),
                String(format: "brightness=%.0f", recipe.brightness),
                String(format: "blackPoint=%.0f", recipe.blackPoint),
            ].joined(separator: ","),
        ]
    }
}

extension AppleAuto {
    /// The filters and their amounts, bounded, for a log line.
    nonisolated var logValue: String {
        var parts: [String] = []
        if let faceBalance {
            parts.append(String(format: "faceBalance(%.3f,%.3f)", faceBalance.origI, faceBalance.origQ))
        }
        if let vibrance {
            parts.append(String(format: "vibrance=%.3f", vibrance))
        }
        if let toneCurve {
            parts.append("toneCurve=" + toneCurve.map { String(format: "%.2f:%.2f", $0.x, $0.y) }.joined(separator: "/"))
        }
        if let shadowAmount {
            parts.append(String(format: "shadows=%.3f", shadowAmount))
        }
        return parts.isEmpty ? "none" : parts.joined(separator: ",")
    }
}

/// What a fit found: the recipe with Auto's values and how close it comes to Apple's result.
nonisolated struct AutoAdjustmentResult: Equatable, Sendable {
    /// `base` with every adjustment Auto sets replaced; geometry and trim untouched.
    var recipe: EditRecipe
    /// Mean CIELAB ΔE between Otos's rendering with `recipe` and Apple's result, at the fit's
    /// size; about 1 is just visible side by side.
    var deltaE: Double
    /// Core Image renders the fit made, a RAW's developments among them.
    var renders: Int
    /// RAW developments among `renders`.
    var developments: Int
    /// ΔE at the end of each stage of the fit, in order.
    var stages: [Double]
}

/// Finds the slider values with which Otos's chain reproduces Apple's Auto (see the guide on
/// `AutoAdjustment`). Synchronous and blocking: it runs on its caller's render queue, which
/// owns the picture and its RAW filter.
nonisolated struct AutoAdjustmentFit {
    let context: CIContext
    /// How two colors' difference is measured: CIELAB for SDR, ICtCp for HDR.
    let metric: ColorMetric
    /// The default look under the sliders (ADR 0073): a RAW drawn with one has every candidate
    /// rendered on top of it, as the photo is, so Auto sets the sliders that, on top of the look,
    /// come nearest Apple's Auto of the photo.
    let look: AppleAuto?

    init(context: CIContext = CIContext(options: [.cacheIntermediates: false]), metric: ColorMetric = .cielab, look: AppleAuto? = nil) {
        self.context = context
        self.metric = metric
        self.look = look
    }

    /// The sliders the fit moves, in the order of its parameter vector.
    enum Slider: Int, CaseIterable {
        case exposure, temperature, tint, brightness, blackPoint, contrast, highlights, shadows, vibrance, saturation

        /// The finite-difference step: a twentieth of a stop, one unit elsewhere.
        var step: Double {
            self == .exposure ? 0.05 : 1
        }

        var range: ClosedRange<Double> {
            switch self {
            case .exposure: -4 ... 4
            case .blackPoint: 0 ... 100
            default: -100 ... 100
            }
        }

        var isPipeline: Bool {
            self == .exposure || self == .temperature || self == .tint
        }
    }

    /// The sliders fitted for `apple`. White balance moves only when Apple balances a face:
    /// Apple's Auto changes color balance through `CIFaceBalance` alone.
    static func sliders(for apple: AppleAuto) -> [Slider] {
        apple.faceBalance == nil ? Slider.allCases.filter { $0 != .temperature && $0 != .tint } : Slider.allCases
    }

    /// Where the search starts: Apple's shadow and vibrance amounts are Otos's own filters'
    /// (`CIHighlightShadowAdjust`, `CIVibrance`), so they carry over as they are. Under a default
    /// look, which holds Apple's Auto already, every slider starts at zero.
    func start(_ apple: AppleAuto, _ sliders: [Slider]) -> [Double] {
        guard look == nil else {
            return sliders.map { _ in 0 }
        }
        return sliders.map { slider in
            switch slider {
            case .shadows: (apple.shadowAmount ?? 0) * 100
            case .vibrance: (apple.vibrance ?? 0) * 100
            default: 0
            }
        }
    }

    // MARK: Stills

    /// Fits a picture that is not a RAW (a decoded still, a video's frames) to `apple`.
    func fitStill(_ picture: CIImage, apple: AppleAuto, base: EditRecipe = .neutral) -> AutoAdjustmentResult {
        let sliders = Self.sliders(for: apple)
        return fit(picture, toward: apple.applied(to:), sliders: sliders, start: start(apple, sliders), base: base, faces: apple)
    }

    /// Fits `sliders` so that a picture that is not a RAW, with them, looks like `look` of it.
    func fit(
        _ picture: CIImage,
        toward look: (CIImage) -> CIImage,
        sliders: [Slider],
        start: [Double],
        base: EditRecipe = .neutral,
        longEdge: Double = AutoAdjustment.fitLongEdge,
        faces: AppleAuto? = nil
    ) -> AutoAdjustmentResult {
        var counter = RenderCounter()
        let small = cached(scaled(picture, to: longEdge), &counter)
        let looked = look(small)
        let target = FitTarget(colors: color(looked, &counter), weights: faces.flatMap { faceWeights($0, small, &counter) })
        counter.renders += 2
        let begin = starts(small, look: looked, sliders: sliders, from: start)
        let search = stillSearch(small, target: target, sliders: sliders, starts: begin, base: base, &counter)
        let recipe = Self.snapped(Self.recipe(base, sliders, search.best), isRAW: false)
        let error = meanDeltaE(color(ImageRenderer.applying(recipe, toDevelopedRAW: false, look: self.look, small), &counter), target.colors)
        return AutoAdjustmentResult(recipe: recipe, deltaE: error, renders: counter.renders, developments: 0, stages: [search.cost, error])
    }

    /// The search, from each of `starts`, keeping the better end: the sliders can brighten a
    /// picture by Exposure or by Highlights and Shadows, and one start can settle in the wrong
    /// one (measured).
    private func stillSearch(
        _ small: CIImage,
        target: FitTarget,
        sliders: [Slider],
        starts: [[Double]],
        base: EditRecipe,
        isRAW: Bool = false,
        _ counter: inout RenderCounter
    ) -> LevenbergMarquardt.Outcome {
        stillSearches(small, target: target, sliders: sliders, starts: starts, base: base, isRAW: isRAW, &counter)
            .min { $0.cost < $1.cost }!
    }

    /// Each start's search's end.
    private func stillSearches(
        _ small: CIImage,
        target: FitTarget,
        sliders: [Slider],
        starts: [[Double]],
        base: EditRecipe,
        isRAW: Bool = false,
        _ counter: inout RenderCounter
    ) -> [LevenbergMarquardt.Outcome] {
        var renders = 0
        var outcomes: [LevenbergMarquardt.Outcome] = []
        for start in starts {
            let outcome = LevenbergMarquardt.minimize(
                start: start,
                steps: sliders.map(\.step),
                ranges: sliders.map(\.range),
                trials: 3,
                maxIterations: 10,
                central: true,
                tolerance: 1e-3
            ) { candidates in
                renders += 1
                return colors(candidates.map {
                    ImageRenderer.applying(Self.recipe(base, sliders, $0), toDevelopedRAW: isRAW, look: look, small)
                })
                .map { residuals($0, target) }
            }
            outcomes.append(outcome)
        }
        counter.renders += renders
        return outcomes
    }

    /// Where the search starts: from Apple's own amounts with no exposure, and again with the
    /// exposure that moves the picture's median luminance where Apple's look puts it.
    func starts(_ picture: CIImage, look: CIImage, sliders: [Slider], from start: [Double]) -> [[Double]] {
        guard let index = sliders.firstIndex(of: .exposure) else { return [start] }
        let before = HDRMatch.profile(picture, context: context)
        let after = HDRMatch.profile(look, context: context)
        guard before.count > 3, after.count > 3 else { return [start] }
        var exposed = start
        exposed[index] = min(max(after[3] - before[3], -2), 2)
        return abs(exposed[index] - start[index]) < 0.05 ? [start] : [start, exposed]
    }

    // MARK: RAWs

    /// Fits a RAW to `apple`. `develop` develops the RAW with a recipe's pipeline values
    /// (exposure, white balance in kelvin and tint) at the fit's size, framed as Auto reads it;
    /// `asShotWhite` is its as-shot white balance, which the search starts from.
    ///
    /// Three stages. The sliders are searched on the as-shot development with exposure and white
    /// balance moved as a still's, which costs no development. Then the search continues in the
    /// RAW's own pipeline: each candidate is developed, and how exposure and white balance change
    /// the development is measured once, at the start. Last, the sliders after development are
    /// refined on the final development.
    func fitRAW(
        develop: (EditRecipe) throws -> CIImage,
        asShotWhite: (temperature: Double, tint: Double),
        apple: AppleAuto,
        base: EditRecipe = .neutral
    ) throws -> AutoAdjustmentResult {
        var counter = RenderCounter()
        var developments: [[Double]: CIImage] = [:]
        var size: CGSize?
        /// Each development is rendered once and kept, by its pipeline values.
        func developed(_ recipe: EditRecipe) throws -> CIImage {
            let key = [recipe.exposure, recipe.temperature ?? 0, recipe.tint ?? 0]
            if let image = developments[key] {
                return image
            }
            let image = try cached(scaled(develop(recipe), to: AutoAdjustment.fitLongEdge), &counter)
            // Every development of one fit has the same pixels; one that does not cannot be
            // compared with the target.
            guard image.extent.width >= 1, size == nil || image.extent.size == size else {
                throw ImageRenderer.RenderError.renderFailed
            }
            size = image.extent.size
            counter.developments += 1
            developments[key] = image
            return image
        }
        var asShot = base
        asShot.temperature = asShotWhite.temperature
        asShot.tint = asShotWhite.tint
        let small = try developed(asShot)
        let target = FitTarget(colors: color(apple.applied(to: small), &counter), weights: faceWeights(apple, small, &counter))
        let sliders = Self.sliders(for: apple)
        counter.renders += 2
        let emulatedStarts = starts(small, look: apple.applied(to: small), sliders: sliders, from: start(apple, sliders))
        let ends = stillSearches(small, target: target, sliders: sliders, starts: emulatedStarts, base: base, &counter)
        let emulated = ends.min { $0.cost < $1.cost }!

        /// The RAW's own pipeline. Temperature is searched in mireds from as shot, the way the
        /// still's moves; white balance starts at as shot, where its measured effect is exact.
        func rawRecipe(_ vector: [Double]) -> EditRecipe {
            var recipe = Self.recipe(base, sliders, vector)
            recipe.temperature = Self.rawTemperature(asShot: asShotWhite.temperature, mireds: sliders.firstIndex(of: .temperature).map { vector[$0] } ?? 0)
            recipe.tint = min(max(asShotWhite.tint + (sliders.firstIndex(of: .tint).map { vector[$0] } ?? 0), -150), 150)
            return recipe
        }
        // Every slider again, each candidate developed; how exposure and white balance change the
        // development is measured once, at the start. White balance starts from as shot or from
        // the emulated search's, whichever renders nearer the target, so the search never begins
        // worse than the emulated one ended.
        let pipelineIndices = sliders.indices.filter { sliders[$0].isPipeline }
        var failure: (any Error)?
        func rendered(_ vectors: [[Double]]) -> [[Float]] {
            counter.renders += 1
            do {
                let images = try vectors.map { vector -> CIImage in
                    let recipe = rawRecipe(vector)
                    return try ImageRenderer.applying(recipe, toDevelopedRAW: true, look: look, developed(recipe))
                }
                return colors(images).map { residuals($0, target) }
            } catch {
                failure = error
                return vectors.map { _ in [] }
            }
        }
        // Each emulated end is tried as it is and with white balance back at as shot: the
        // emulated white balance is not the pipeline's, nor is the emulated exposure, so the
        // pipeline judges which end to continue from.
        var starts: [[Double]] = []
        for end in ends {
            var asShot = end.best
            for index in pipelineIndices where sliders[index] != .exposure {
                asShot[index] = 0
            }
            for start in [asShot, end.best] where !starts.contains(start) {
                starts.append(start)
            }
        }
        let startCosts = rendered(starts).map { residual in
            residual.isEmpty ? Double.infinity : LevenbergMarquardt.meanLength(residual)
        }
        if let failure {
            throw failure
        }
        let pipeline = LevenbergMarquardt.minimize(
            start: starts[startCosts.indices.min { startCosts[$0] < startCosts[$1] }!],
            steps: sliders.map(\.step),
            ranges: sliders.map { $0 == .tint ? -150 ... 150 : $0.range },
            trials: 1,
            maxIterations: 5,
            measuredOnce: Set(pipelineIndices),
            evaluate: rendered
        )
        if let failure {
            throw failure
        }
        let pipelineBest = pipeline.best

        // The pipeline is settled at the slider's steps; the sliders after it are refined on its
        // development.
        let settled = Self.snapped(rawRecipe(pipelineBest), isRAW: true)
        let final = try developed(settled)
        let after = sliders.filter { !$0.isPipeline }
        let refined = stillSearch(
            final,
            target: target,
            sliders: after,
            starts: [after.map { pipelineBest[sliders.firstIndex(of: $0)!] }],
            base: settled,
            isRAW: true,
            &counter
        )
        let recipe = Self.snapped(Self.recipe(settled, after, refined.best), isRAW: true)
        let error = meanDeltaE(color(ImageRenderer.applying(recipe, toDevelopedRAW: true, look: look, final), &counter), target.colors)
        return AutoAdjustmentResult(
            recipe: recipe,
            deltaE: error,
            renders: counter.renders,
            developments: counter.developments,
            stages: [emulated.cost, pipeline.cost, refined.cost, error]
        )
    }

    /// The kelvin a RAW's pipeline takes for a white balance `mireds` cooler than as shot, the
    /// direction a still's positive temperature moves (`ImageRenderer.relativeWhiteBalance`).
    static func rawTemperature(asShot: Double, mireds: Double) -> Double {
        let range = EditControl.rawTemperatureRange
        let mired = min(max(1_000_000 / asShot - mireds, 1_000_000 / range.upperBound), 1_000_000 / range.lowerBound)
        return 1_000_000 / mired
    }

    // MARK: Recipes

    /// `base` with `sliders` set to `vector`'s values, a still's white balance relative.
    static func recipe(_ base: EditRecipe, _ sliders: [Slider], _ vector: [Double]) -> EditRecipe {
        var recipe = base
        for (slider, value) in zip(sliders, vector) {
            switch slider {
            case .exposure: recipe.exposure = value
            case .temperature: recipe.temperature = value
            case .tint: recipe.tint = value
            case .contrast: recipe.contrast = value
            case .highlights: recipe.highlights = value
            case .shadows: recipe.shadows = value
            case .vibrance: recipe.vibrance = value
            case .saturation: recipe.saturation = value
            case .brightness: recipe.brightness = value
            case .blackPoint: recipe.blackPoint = value
            }
        }
        return recipe
    }

    /// The recipe at the precision the panel shows (`EditControl.formatted`): exposure to a
    /// hundredth of a stop, kelvin and every other value whole, so what is stored is what is
    /// shown. A still's white balance at zero is as shot.
    static func snapped(_ recipe: EditRecipe, isRAW: Bool) -> EditRecipe {
        var snapped = recipe
        snapped.exposure = (recipe.exposure * 100).rounded() / 100
        snapped.contrast = recipe.contrast.rounded()
        snapped.highlights = recipe.highlights.rounded()
        snapped.shadows = recipe.shadows.rounded()
        snapped.vibrance = recipe.vibrance.rounded()
        snapped.saturation = recipe.saturation.rounded()
        snapped.brightness = recipe.brightness.rounded()
        snapped.blackPoint = recipe.blackPoint.rounded()
        snapped.temperature = recipe.temperature.map { $0.rounded() }.flatMap { !isRAW && $0 == 0 ? nil : $0 }
        snapped.tint = recipe.tint.map { $0.rounded() }.flatMap { !isRAW && $0 == 0 ? nil : $0 }
        return snapped
    }

    // MARK: Pixels

    /// A video's frames side by side in a square-ish grid, each scaled to `longEdge`, so one fit
    /// covers them all.
    func mosaic(_ frames: [CIImage], longEdge: Double) -> CIImage {
        guard let first = frames.first else { return .empty() }
        let columns = Int(Double(frames.count).squareRoot().rounded(.up))
        let tile = scaled(first, to: longEdge).extent.size
        var canvas = CIImage.empty()
        for (index, frame) in frames.enumerated() {
            let placed = scaled(frame, to: longEdge).cropped(to: CGRect(origin: .zero, size: tile))
            canvas = placed.transformed(by: CGAffineTransform(
                translationX: Double(index % columns) * tile.width,
                y: Double(index / columns) * tile.height
            )).composited(over: canvas)
        }
        let rows = (frames.count + columns - 1) / columns
        return canvas.cropped(to: CGRect(x: 0, y: 0, width: tile.width * Double(columns), height: tile.height * Double(rows)))
    }

    struct RenderCounter {
        var renders = 0
        var developments = 0
    }

    func scaled(_ image: CIImage, to longEdge: Double) -> CIImage {
        let extent = image.extent
        let scale = min(1, longEdge / max(extent.width, extent.height))
        let moved = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        guard scale < 0.999 else {
            return moved.cropped(to: CGRect(x: 0, y: 0, width: extent.width.rounded(.down), height: extent.height.rounded(.down)))
        }
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = moved
        filter.scale = Float(scale)
        filter.aspectRatio = 1
        let size = CGSize(width: (extent.width * scale).rounded(.down), height: (extent.height * scale).rounded(.down))
        return (filter.outputImage ?? moved).cropped(to: CGRect(origin: .zero, size: size))
    }

    func cached(_ image: CIImage) -> CIImage {
        var counter = RenderCounter()
        return cached(image, &counter)
    }

    /// `image` rendered once into memory, so every candidate starts from its pixels rather than
    /// from the work that made them. It keeps the image's content headroom, which a bitmap does
    /// not carry and Highlights and Shadows read as the peak (`LocalContrast.peak`).
    func cached(_ image: CIImage, _ counter: inout RenderCounter) -> CIImage {
        counter.renders += 1
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        var pixels = [Float](repeating: 0, count: max(width * height * 4, 4))
        context.render(image, toBitmap: &pixels, rowBytes: width * 16, bounds: extent, format: .RGBAf, colorSpace: Self.linear)
        let data = pixels.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16, size: extent.size, format: .RGBAf, colorSpace: Self.linear)
            .settingContentHeadroom(image.contentHeadroom)
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }

    func color(_ image: CIImage, _ counter: inout RenderCounter) -> [Float] {
        counter.renders += 1
        return colors([image])[0]
    }

    /// Every pixel of each image in the metric's coordinates, all rendered in one Core Image
    /// render: a render's fixed cost, not its pixels, is most of a small candidate's
    /// (measured), so a search's candidates are laid one above another and rendered together.
    /// Each keeps its own extent's pixels; Core Image computes each candidate's filters from
    /// its own input, so neighbors never bleed into one another. Linear and unclipped, so a
    /// color outside sRGB or above reference white is measured where it is. Each image's
    /// coordinates come three to a pixel.
    func colors(_ images: [CIImage]) -> [[Float]] {
        guard let first = images.first else { return [] }
        let tile = first.extent.integral
        let width = Int(tile.width), height = Int(tile.height)
        guard width > 0, height > 0 else { return images.map { _ in [] } }
        var canvas = CIImage.empty()
        for (index, image) in images.enumerated() {
            let placed = image.cropped(to: tile).transformed(by: CGAffineTransform(
                translationX: -tile.minX, y: -tile.minY + Double(index * height)
            ))
            canvas = placed.composited(over: canvas)
        }
        var pixels = [Float](repeating: 0, count: width * height * images.count * 4)
        context.render(
            canvas,
            toBitmap: &pixels,
            rowBytes: width * 16,
            bounds: CGRect(x: 0, y: 0, width: width, height: height * images.count),
            format: .RGBAf,
            colorSpace: Self.linear
        )
        let perImage = width * height
        return pixels.withUnsafeBufferPointer { rendered in
            images.indices.map { image in
                // Rows come top first, so the image laid lowest is last in memory.
                let offset = (images.count - 1 - image) * perImage * 4
                return metric.coordinates(UnsafeBufferPointer(rebasing: rendered[offset ..< offset + perImage * 4]))
            }
        }
    }

    /// What a search aims at: the target's pixels, and how much each pixel counts.
    struct FitTarget {
        /// Three coordinates a pixel.
        let colors: [Float]
        /// Each pixel's weight, averaging 1; nil weighs every pixel alike.
        let weights: [Float]?
    }

    /// The share of the fit a face's skin carries when Apple balances a face. Temperature and
    /// Tint are global and `CIFaceBalance` moves skin toward a reference tone, so a fit over the
    /// whole picture lets the skin stay off for the sake of everything else. On the reference
    /// set's 19 photos with a face balance, half the weight on skin lowered the skin's mean ΔE
    /// from 2.25 to 1.72 and raised the whole picture's from 1.53 to 1.65 (research
    /// 2026-11-29-auto).
    static let faceShare: Float = 0.5
    /// The skin is the tenth of the picture that Apple's face balance changes most.
    static let skinFraction = 0.1

    /// Weights that give the skin `faceShare` of the fit, or nil when Apple balances no face.
    func faceWeights(_ apple: AppleAuto, _ small: CIImage, _ counter: inout RenderCounter) -> [Float]? {
        guard apple.faceBalance != nil else { return nil }
        var withoutFace = apple
        withoutFace.faceBalance = nil
        let balanced = color(apple.applied(to: small), &counter)
        let unbalanced = color(withoutFace.applied(to: small), &counter)
        guard balanced.count == unbalanced.count else { return nil }
        return Self.faceWeights(changes: LevenbergMarquardt.lengths(vDSP.subtract(balanced, unbalanced)))
    }

    /// Weights from how much the face balance changes each pixel: the `skinFraction` changed
    /// most share `faceShare` of the total, the rest share what is left; the mean weight is 1.
    static func faceWeights(changes: [Float]) -> [Float]? {
        guard changes.count > 1 else { return nil }
        let cut = changes.sorted()[min(changes.count - 1, Int((1 - skinFraction) * Double(changes.count)))]
        let skin = changes.map { $0 >= cut }
        let skinCount = Float(skin.filter(\.self).count), count = Float(changes.count)
        guard skinCount > 0, skinCount < count, cut > 0 else { return nil }
        return skin.map { $0 ? faceShare / skinCount * count : (1 - faceShare) / (count - skinCount) * count }
    }

    /// The candidate's differences from the target, three per pixel, each pixel's scaled by its
    /// weight so its length counts by it.
    func residuals(_ candidate: [Float], _ target: FitTarget) -> [Float] {
        guard candidate.count == target.colors.count else { return [] }
        let difference = vDSP.subtract(candidate, target.colors)
        return target.weights.map { LevenbergMarquardt.weigh(difference, $0) } ?? difference
    }

    static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
}

/// How Auto measures a difference of color, as coordinates whose Euclidean distance is the
/// difference: CIELAB's ΔE (CIE76) for SDR, where about 1 is just visible side by side; ICtCp's
/// ΔE_ITP (ITU-R BT.2124) for HDR, where 1 is just noticeable. Both read linear extended sRGB,
/// for HDR with 1.0 at reference white (203 cd/m², ITU-R BT.2408), as Core Image decodes HLG.
nonisolated enum ColorMetric: Sendable {
    case cielab
    case ictcp

    /// The coordinates of `rgba`'s pixels (four floats a pixel, linear extended sRGB), three a
    /// pixel. Computed a channel at a time with Accelerate.
    func coordinates(_ rgba: UnsafeBufferPointer<Float>) -> [Float] {
        let count = rgba.count / 4
        guard count > 0, let base = rgba.baseAddress else { return [] }
        func channel(_ offset: Int) -> [Float] {
            var out = [Float](repeating: 0, count: count)
            var one: Float = 1
            out.withUnsafeMutableBufferPointer { out in
                vDSP_vsmul(base + offset, 4, &one, out.baseAddress!, 1, vDSP_Length(count))
            }
            return out
        }
        let (red, green, blue) = (channel(0), channel(1), channel(2))
        let (first, second, third) = switch self {
        case .cielab: Self.lab(red, green, blue)
        case .ictcp: Self.itp(red, green, blue)
        }
        var out = [Float](repeating: 0, count: count * 3)
        out.withUnsafeMutableBufferPointer { out in
            for (component, values) in [first, second, third].enumerated() {
                var one: Float = 1
                values.withUnsafeBufferPointer { values in
                    vDSP_vsmul(values.baseAddress!, 1, &one, out.baseAddress! + component, 3, vDSP_Length(count))
                }
            }
        }
        return out
    }

    /// `a·x + b·y + c·z`, element by element.
    private static func mix(_ x: [Float], _ a: Float, _ y: [Float], _ b: Float, _ z: [Float], _ c: Float) -> [Float] {
        vDSP.add(vDSP.add(multiplication: (x, a), multiplication: (y, b)), vDSP.multiply(c, z))
    }

    private static func cubeRoot(_ values: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: values.count)
        var count = Int32(values.count)
        values.withUnsafeBufferPointer { values in
            out.withUnsafeMutableBufferPointer { out in
                vvcbrtf(out.baseAddress!, values.baseAddress!, &count)
            }
        }
        return out
    }

    /// CIELAB (D65), CIE 1976.
    private static func lab(_ red: [Float], _ green: [Float], _ blue: [Float]) -> ([Float], [Float], [Float]) {
        /// f(t) is ∛t above 0.008856 and 7.787 t + 16/116 below; both meet there, so it is
        /// ∛max(t, 0.008856) plus 7.787 times how far t falls below it.
        func f(_ t: [Float]) -> [Float] {
            let knee: Float = 0.008856
            let above = cubeRoot(vDSP.threshold(t, to: knee, with: .clampToThreshold))
            let below = vDSP.multiply(7.787, vDSP.clip(vDSP.add(-knee, t), to: -Float.greatestFiniteMagnitude ... 0))
            return vDSP.add(above, below)
        }
        let fx = f(mix(red, 0.4124 / 0.95047, green, 0.3576 / 0.95047, blue, 0.1805 / 0.95047))
        let fy = f(mix(red, 0.2126, green, 0.7152, blue, 0.0722))
        let fz = f(mix(red, 0.0193 / 1.08883, green, 0.1192 / 1.08883, blue, 0.9505 / 1.08883))
        return (
            vDSP.add(-16, vDSP.multiply(116, fy)),
            vDSP.multiply(500, vDSP.subtract(fx, fy)),
            vDSP.multiply(200, vDSP.subtract(fy, fz))
        )
    }

    /// (720 I, 360 Ct, 720 Cp): sRGB primaries to BT.2020, to absolute light, PQ-encoded LMS
    /// (ITU-R BT.2100), then ICtCp scaled as BT.2124's ΔE_ITP weighs it.
    private static func itp(_ red: [Float], _ green: [Float], _ blue: [Float]) -> ([Float], [Float], [Float]) {
        func positive(_ values: [Float]) -> [Float] {
            vDSP.threshold(values, to: 0, with: .clampToThreshold)
        }
        let r = positive(mix(red, 0.6274, green, 0.3293, blue, 0.0433))
        let g = positive(mix(red, 0.0691, green, 0.9195, blue, 0.0114))
        let b = positive(mix(red, 0.0164, green, 0.0880, blue, 0.8956))
        let scale: Float = 203 / 10000 / 4096
        func pq(_ value: [Float]) -> [Float] {
            let m1: Float = 2610 / 16384, m2: Float = 2523 / 4096 * 128
            let c1: Float = 3424 / 4096, c2: Float = 2413 / 4096 * 32, c3: Float = 2392 / 4096 * 32
            let power = vForce.pow(bases: vDSP.multiply(scale, value), exponents: [Float](repeating: m1, count: value.count))
            let ratio = vDSP.divide(vDSP.add(c1, vDSP.multiply(c2, power)), vDSP.add(1, vDSP.multiply(c3, power)))
            return vForce.pow(bases: ratio, exponents: [Float](repeating: m2, count: value.count))
        }
        let l = pq(mix(r, 1688, g, 2146, b, 262))
        let m = pq(mix(r, 683, g, 2951, b, 462))
        let s = pq(mix(r, 99, g, 309, b, 3688))
        return (
            vDSP.multiply(360, vDSP.add(l, m)),
            vDSP.multiply(360 / 4096, mix(l, 6610, m, -13613, s, 7003)),
            vDSP.multiply(720 / 4096, mix(l, 17933, m, -17390, s, -543))
        )
    }
}

/// Mean ΔE between two pictures' coordinates (three a pixel) in one metric.
nonisolated func meanDeltaE(_ a: [Float], _ b: [Float]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return .infinity }
    return LevenbergMarquardt.meanLength(vDSP.subtract(a, b))
}

/// Levenberg–Marquardt on residuals that come in batches: every candidate an iteration needs
/// (the Jacobian's forward differences, then the trial steps) is handed to `evaluate` at once,
/// so a batch is one render. Each coordinate stays inside its range. The cost reported is the
/// mean ΔE of the residuals (three per pixel); the steps minimize their sum of squares.
nonisolated enum LevenbergMarquardt {
    struct Outcome {
        var best: [Double]
        var cost: Double
        var evaluations: Int
        var iterations: Int
    }

    /// `measuredOnce` are coordinates whose Jacobian column is measured at the start only, for
    /// columns that cost a development each and barely change over a fit's moves. `trials` step
    /// lengths are tried per iteration, one batch; with one, a rejected step is retried shorter.
    static func minimize(
        start: [Double],
        steps: [Double],
        ranges: [ClosedRange<Double>],
        trials: Int,
        maxIterations: Int,
        central: Bool = false,
        tolerance: Double = 1e-3,
        measuredOnce: Set<Int> = [],
        evaluate: ([[Double]]) -> [[Float]]
    ) -> Outcome {
        let count = start.count
        func clamped(_ point: [Double]) -> [Double] {
            point.indices.map { min(max(point[$0], ranges[$0].lowerBound), ranges[$0].upperBound) }
        }
        var point = clamped(start)
        var evaluations = 1
        guard var residual = evaluate([point]).first, !residual.isEmpty else {
            return Outcome(best: point, cost: .infinity, evaluations: evaluations, iterations: 0)
        }
        var cost = meanLength(residual)
        var lambda = 1e-2
        var columns = [[Float]](repeating: [], count: count)
        var iterations = 0
        // Set when a step failed on columns measured earlier: the next iteration measures them
        // again rather than giving up on a stale slope.
        var remeasure = true
        while iterations < maxIterations {
            iterations += 1
            // The Jacobian, by differences on both sides of the point where the batch allows
            // (a slider's response bends at zero), one-sided at the end of a range.
            let measured = (0 ..< count).filter { remeasure || !measuredOnce.contains($0) }
            let reused = measured.count < count
            remeasure = false
            var probes: [[Double]] = []
            var spans: [Span] = []
            for index in measured {
                let canRise = point[index] + steps[index] <= ranges[index].upperBound
                let canFall = point[index] - steps[index] >= ranges[index].lowerBound
                let rise = canRise ? steps[index] : nil
                let fall = canFall && (central || !canRise) ? -steps[index] : nil
                var up: Int?
                var down: Int?
                for offset in [rise, fall].compactMap(\.self) {
                    var probe = point
                    probe[index] += offset
                    if offset > 0 {
                        up = probes.count
                    } else {
                        down = probes.count
                    }
                    probes.append(probe)
                }
                spans.append(Span(index: index, up: up, down: down, width: Float(abs(rise ?? 0) + abs(fall ?? 0))))
            }
            let probed = probes.isEmpty ? [] : evaluate(probes)
            evaluations += probes.count
            guard probed.allSatisfy({ $0.count == residual.count }) else { break }
            for span in spans where span.width > 0 {
                let high = span.up.map { probed[$0] } ?? residual
                let low = span.down.map { probed[$0] } ?? residual
                columns[span.index] = vDSP.divide(vDSP.subtract(high, low), span.width)
            }
            // Mean ΔE is a sum of per-pixel lengths, not of squares: each pixel's terms are weighed
            // by one over its current length (iteratively reweighted least squares), so the step
            // aims at the mean rather than letting a few far pixels pull it.
            let weights = pixelWeights(residual)
            let weighted = columns.map { weigh($0, weights) }
            var normal = [[Double]](repeating: [Double](repeating: 0, count: count), count: count)
            var gradient = [Double](repeating: 0, count: count)
            for row in 0 ..< count {
                gradient[row] = Double(vDSP.dot(weighted[row], residual))
                for column in row ..< count {
                    normal[row][column] = Double(vDSP.dot(weighted[row], columns[column]))
                    normal[column][row] = normal[row][column]
                }
            }
            var improved = false
            var accepted = false
            for _ in 0 ..< 4 {
                let lambdas = trials == 1 ? [lambda] : (0 ..< trials).map { lambda * pow(10, Double($0 - trials / 2)) }
                // Marquardt's damping, scaled by each coordinate's own curvature. A coordinate the
                // picture does not respond to here (Shadows on a picture with no region darker than
                // its surroundings) has none, and is held still rather than flung by noise.
                let largest = (0 ..< count).map { normal[$0][$0] }.max() ?? 0
                let held = Set((0 ..< count).filter { normal[$0][$0] <= largest * 1e-9 })
                let candidates = lambdas.compactMap { damping -> [Double]? in
                    var damped = normal
                    var pull = gradient.map { -$0 }
                    for index in 0 ..< count {
                        if held.contains(index) {
                            for other in 0 ..< count {
                                damped[index][other] = 0
                                damped[other][index] = 0
                            }
                            damped[index][index] = 1
                            pull[index] = 0
                        } else {
                            damped[index][index] += damping * normal[index][index]
                        }
                    }
                    guard let step = solve(damped, pull) else { return nil }
                    return clamped(zip(point, step).map(+))
                }
                guard !candidates.isEmpty else { break }
                let tried = evaluate(candidates)
                evaluations += candidates.count
                let costs = tried.map { $0.count == residual.count ? meanLength($0) : .infinity }
                let best = costs.indices.min { costs[$0] < costs[$1] }!
                if costs[best] < cost {
                    let gain = (cost - costs[best]) / cost
                    point = candidates[best]
                    residual = tried[best]
                    cost = costs[best]
                    lambda = max(lambdas[best] / 3, 1e-7)
                    improved = gain > tolerance
                    accepted = true
                    break
                }
                lambda = min(lambdas.max()! * 10, 1e7)
            }
            if !improved {
                guard reused, !accepted else { break }
                remeasure = true
            }
        }
        return Outcome(best: point, cost: cost, evaluations: evaluations, iterations: iterations)
    }

    /// One coordinate's difference: which probes went up and down from the point, and how far
    /// apart they are.
    private struct Span {
        let index: Int
        let up: Int?
        let down: Int?
        let width: Float
    }

    // The vector arithmetic runs through Accelerate: it is most of a search's work after the
    // renders, and Accelerate's speed does not depend on how the app was compiled (tests build
    // unoptimized, where the same loops in Swift were forty times slower, measured).

    /// Each pixel's residual length.
    static func lengths(_ residual: [Float]) -> [Float] {
        let pixels = residual.count / 3
        guard pixels > 0 else { return [] }
        let squares = vDSP.square(residual)
        var sums = [Float](repeating: 0, count: pixels)
        squares.withUnsafeBufferPointer { squares in
            sums.withUnsafeMutableBufferPointer { sums in
                guard let base = squares.baseAddress, let out = sums.baseAddress else { return }
                vDSP_vadd(base, 3, base + 1, 3, out, 1, vDSP_Length(pixels))
                vDSP_vadd(out, 1, base + 2, 3, out, 1, vDSP_Length(pixels))
            }
        }
        return vForce.sqrt(sums)
    }

    /// One over each pixel's residual length, floored at a tenth of a ΔE so a pixel already
    /// matched does not dominate.
    private static func pixelWeights(_ residual: [Float]) -> [Float] {
        let floored = vDSP.threshold(lengths(residual), to: 0.1, with: .clampToThreshold)
        return vForce.reciprocal(floored)
    }

    /// A column with each pixel's three terms multiplied by its weight.
    static func weigh(_ column: [Float], _ weights: [Float]) -> [Float] {
        let pixels = weights.count
        guard column.count == pixels * 3 else { return column }
        var out = [Float](repeating: 0, count: column.count)
        column.withUnsafeBufferPointer { column in
            weights.withUnsafeBufferPointer { weights in
                out.withUnsafeMutableBufferPointer { out in
                    guard let source = column.baseAddress, let weight = weights.baseAddress, let target = out.baseAddress else { return }
                    for component in 0 ..< 3 {
                        vDSP_vmul(source + component, 3, weight, 1, target + component, 3, vDSP_Length(pixels))
                    }
                }
            }
        }
        return out
    }

    static func meanLength(_ residual: [Float]) -> Double {
        let lengths = lengths(residual)
        return lengths.isEmpty ? 0 : Double(vDSP.mean(lengths))
    }

    /// Solves `matrix · x = vector` by Gaussian elimination with partial pivoting; nil when the
    /// matrix is singular.
    static func solve(_ matrix: [[Double]], _ vector: [Double]) -> [Double]? {
        let count = vector.count
        var a = matrix
        var b = vector
        for column in 0 ..< count {
            let pivot = (column ..< count).max { abs(a[$0][column]) < abs(a[$1][column]) }!
            guard abs(a[pivot][column]) > 1e-12 else { return nil }
            a.swapAt(column, pivot)
            b.swapAt(column, pivot)
            for row in column + 1 ..< count {
                let factor = a[row][column] / a[column][column]
                for k in column ..< count {
                    a[row][k] -= factor * a[column][k]
                }
                b[row] -= factor * b[column]
            }
        }
        var x = [Double](repeating: 0, count: count)
        for row in stride(from: count - 1, through: 0, by: -1) {
            var sum = b[row]
            for k in row + 1 ..< count {
                sum -= a[row][k] * x[k]
            }
            x[row] = sum / a[row][row]
        }
        return x
    }
}

/// HDR video's Auto (ADR 0066): the clip's luminance distribution moved onto the typical
/// distribution of iPhone HDR video by one smooth, monotone curve in log luminance (histogram
/// specification at eight percentiles), with the scene's own key kept within a bound so a night
/// stays a night. Apple's Auto is SDR-referred: on HLG camera clips it lifts 0.2–0.64 stops when
/// 2.3–3.2 are needed to look like iPhone video (research 2026-11-29-auto).
nonisolated enum HDRMatch {
    /// The sliders an HDR video's Auto fits: Exposure carries the curve's level, Brightness and
    /// Black Point its shape (a camera's daylight clip: ΔE_ITP 5.93 with Exposure alone, 1.36 with
    /// the three; research 2026-11-29-auto). Contrast is left out: it added little.
    static let sliders: [AutoAdjustmentFit.Slider] = [.exposure, .brightness, .blackPoint]
    /// The local contrast a neutral camera HDR clip is rendered with (owner, 2026-11-30; ADR
    /// 0072): its shadow regions lifted in full, its bright regions held back a little. Auto sets
    /// them and fits the three sliders with them in place, so the clip's luminance still lands on
    /// the match. The values the local contrast research's stills were judged at (research
    /// 2026-12-01: Highlights −50 dimmed a night scene's torch pools; −30 holds them).
    static let localContrast = (shadows: 100.0, highlights: -30.0)

    /// The percentiles matched.
    static let percentiles = [0.01, 0.05, 0.25, 0.5, 0.75, 0.95, 0.99, 0.999]
    /// iPhone Dolby Vision video's luminance at `percentiles`, in stops from reference white: per
    /// clip the median over 48 evenly spaced frames, then the median across the reference clips.
    static let targetStops = [-8.09, -6.91, -3.59, -1.42, 0.12, 1.43, 1.93, 2.09]
    /// HLG's peak, 1000 cd/m² over reference white's 203, in stops.
    static let peakStops = log2(1000.0 / 203)
    /// The curve's slope above the clip's brightest matched point, a gentle shoulder.
    static let shoulderSlope = 0.3
    /// The percentile the scene's exposure is anchored at: the brightest one percent, which sits
    /// where iPhone puts it whatever the scene.
    static let anchorIndex = 6
    /// How many stops the rest of the distribution may move more or less than the anchor: the
    /// most a scene's key may change.
    static let keyLimit = 1.0

    /// Luminance at `percentiles` of one picture, in stops, from its linear extended sRGB.
    static func profile(_ image: CIImage, context: CIContext) -> [Double] {
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        guard width > 0, height > 0 else { return [] }
        var pixels = [Float](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &pixels, rowBytes: width * 16, bounds: extent, format: .RGBAf, colorSpace: AutoAdjustmentFit.linear)
        let pixelCount = width * height
        var luminance = [Float](repeating: 0, count: pixelCount)
        pixels.withUnsafeBufferPointer { pixels in
            luminance.withUnsafeMutableBufferPointer { out in
                guard let base = pixels.baseAddress, let target = out.baseAddress else { return }
                var red: Float = 0.2126, green: Float = 0.7152, blue: Float = 0.0722
                vDSP_vsmul(base, 4, &red, target, 1, vDSP_Length(pixelCount))
                vDSP_vsma(base + 1, 4, &green, target, 1, target, 1, vDSP_Length(pixelCount))
                vDSP_vsma(base + 2, 4, &blue, target, 1, target, 1, vDSP_Length(pixelCount))
            }
        }
        luminance = vDSP.threshold(luminance, to: 1e-6, with: .clampToThreshold)
        luminance.sort()
        return percentiles.map { log2(Double(luminance[min(luminance.count - 1, Int($0 * Double(luminance.count)))])) }
    }

    /// One profile for a clip's frames: each percentile's median.
    static func median(_ profiles: [[Double]]) -> [Double] {
        let usable = profiles.filter { $0.count == percentiles.count }
        guard !usable.isEmpty else { return [] }
        return percentiles.indices.map { index in AppleAuto.middle(usable.map { $0[index] }) }
    }

    /// The stops each percentile moves to: the target's, except that no percentile moves more
    /// than `keyLimit` stops further than the anchor does.
    static func matched(_ profile: [Double]) -> [Double] {
        let anchor = targetStops[anchorIndex] - profile[anchorIndex]
        return zip(profile, targetStops).map { stops, target in
            stops + min(max(target - stops, anchor - keyLimit), anchor + keyLimit)
        }
    }

    /// The curve from the clip's stops to the matched stops.
    static func curve(_ profile: [Double]) -> Curve {
        Curve(from: profile, to: matched(profile))
    }

    /// A monotone cubic (Fritsch–Carlson) through (from, to) in log2 luminance: a constant gain
    /// below the darkest point, `shoulderSlope` above the brightest, never above HLG's peak.
    struct Curve: Equatable, Sendable {
        let xs: [Double]
        let ys: [Double]
        let slopes: [Double]

        init(from: [Double], to: [Double]) {
            // Strictly increasing pairs only: a flat stretch of the clip would divide by zero.
            var xs: [Double] = []
            var ys: [Double] = []
            for (x, y) in zip(from, to) where xs.isEmpty || (x > xs.last! + 0.05 && y > ys.last!) {
                xs.append(x)
                ys.append(y)
            }
            self.xs = xs
            self.ys = ys
            guard xs.count > 1 else {
                slopes = xs.map { _ in 1 }
                return
            }
            let count = xs.count
            let secants = (0 ..< count - 1).map { (ys[$0 + 1] - ys[$0]) / (xs[$0 + 1] - xs[$0]) }
            var slopes = [secants[0]] + (1 ..< count - 1).map { (secants[$0 - 1] + secants[$0]) / 2 } + [secants[count - 2]]
            for k in 0 ..< count - 1 {
                let a = slopes[k] / secants[k], b = slopes[k + 1] / secants[k]
                let sum = a * a + b * b
                if sum > 9 {
                    let t = 3 / sum.squareRoot()
                    slopes[k] = t * a * secants[k]
                    slopes[k + 1] = t * b * secants[k]
                }
            }
            self.slopes = slopes
        }

        /// Stops out for stops in.
        func callAsFunction(_ x: Double) -> Double {
            guard let first = xs.first, let last = xs.last else { return x }
            let y: Double
            if x <= first {
                y = ys[0] + (x - first)
            } else if x >= last {
                y = ys[ys.count - 1] + (x - last) * HDRMatch.shoulderSlope
            } else {
                var k = 0
                while x > xs[k + 1] {
                    k += 1
                }
                let h = xs[k + 1] - xs[k], t = (x - xs[k]) / h
                let h00 = 2 * t * t * t - 3 * t * t + 1, h10 = t * t * t - 2 * t * t + t
                let h01 = -2 * t * t * t + 3 * t * t, h11 = t * t * t - t * t
                y = h00 * ys[k] + h10 * h * slopes[k] + h01 * ys[k + 1] + h11 * h * slopes[k + 1]
            }
            return min(y, HDRMatch.peakStops)
        }

        /// The curve applied to each channel in linear light, the look Auto's sliders are fitted
        /// to.
        func applied(to image: CIImage) -> CIImage {
            let domain = 8.0, samples = 8192
            var data = [Float]()
            data.reserveCapacity(samples * 3)
            for index in 0 ..< samples {
                let value = domain * Double(index) / Double(samples - 1)
                let out = value <= 1e-6 ? 0 : Float(pow(2, self(log2(value))))
                data += [out, out, out]
            }
            let filter = CIFilter.colorCurves()
            filter.inputImage = image
            filter.curvesData = data.withUnsafeBytes { Data($0) }
            filter.curvesDomain = CIVector(x: 0, y: domain)
            filter.colorSpace = AutoAdjustmentFit.linear
            return (filter.outputImage ?? image).cropped(to: image.extent)
        }
    }
}
