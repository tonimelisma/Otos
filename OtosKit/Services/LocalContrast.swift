import Accelerate
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Metal
import MetalPerformanceShaders
import OSLog

/// Local contrast guide
///
/// Highlights and Shadows (ADR 0072) are one local tone mapper: a local Laplacian filter on log
/// luminance (Paris, Hasinoff and Kautz, SIGGRAPH 2011, in the fast K-level form of Halide's
/// `apps/local_laplacian`, MIT; `OtosKit/Resources/Licenses/Halide-LICENSE.txt`) finds how much
/// brighter or darker each region is than its surroundings, and a gain in stops moves it toward
/// them. Shadows scales the half of the gain that lifts regions darker than their surroundings,
/// Highlights the half that darkens brighter ones, both linearly, so every step of either slider
/// changes the picture (issue #16). The same stage acts on every photo and every video frame, SDR
/// and HDR, wherever `ImageRenderer.applying` runs: the edit pane, stored previews, the video
/// compositor, exports.
///
/// One stage in two parts, both inside the Core Image graph:
/// 1. **Analysis** (`LocalContrastAnalysis`, a `CIImageProcessorKernel`): the picture is read at
///    up to 4K (`analysisInputLongEdge`) and averaged, as logarithms, onto a grid at most `analysisLongEdge` pixels
///    long, whatever the picture's size, so a preview and an export of one photo get the same
///    gain. On that grid, Metal compute kernels build the local Laplacian pyramid, compress the
///    coarsest level about the frame's log-mean (else a flat region far from an edge gets a
///    ramp of gain, research 2026-12-01), shape the gain with the two slider scales and a black
///    guard, and `MPSImageGuidedFilter` fits it, per grid texel, as a linear function of the
///    texel's log RGB.
/// 2. **Apply** (a Core Image kernel): each full-resolution pixel evaluates that linear function
///    at its own log RGB — the guided upsample, which keeps the gain's edges on the picture's
///    edges, so there are no halos — limits a positive gain by its headroom below the peak, and
///    multiplies R, G and B by `2^gain`.
///
/// Values are Core Image's linear working space with 1.0 at reference white. The peak is the
/// source's own headroom: 1.0 for SDR, about 4.93 for HLG (1000 over 203 cd/m²), whatever
/// `CIImage.contentHeadroom` reports above 1. A lift never takes a pixel above the peak, so an HDR
/// frame's highlights keep their range (issue #17). No state is kept between frames: the video
/// compositor renders frames concurrently, and a seek, an export and a poster each get a frame's
/// one look (research 2026-12-01 measured smoothing over time to add lag, not stability).
nonisolated enum LocalContrast {
    /// The long edge of the grid the analysis runs on (a 4K frame's quarter resolution).
    static let analysisLongEdge = 960.0
    /// The analysis reads the picture at most this long (a 4K frame as it is): a larger picture
    /// is scaled down first, so its input is never wider than a Metal texture can be (16384
    /// pixels) and costs no more than a 4K frame's.
    static let analysisInputLongEdge = 3840.0
    /// The coarsest pyramid level's long edge: the scale the whole frame is compressed at.
    static let coarsestLongEdge = 8.0
    /// Intensity levels of the fast local Laplacian (K): 8 is within 0.03 stops of 16.
    static let intensityLevels = 8
    /// Differences up to about this many stops are detail, kept as they are.
    static let detailStops: Float = 1
    /// The slope applied to differences much larger than `detailStops`: how strongly regions are
    /// pulled toward their surroundings at full strength.
    static let regionSlope: Float = 0.4
    /// The span of the log domain, in stops below the peak.
    static let stopsBelowPeak: Float = 14
    /// Where the lift starts and where it is full, in stops below the peak, measured on a region's
    /// level: the noise floor is not lifted.
    static let blackGuard: ClosedRange<Float> = -13 ... -10
    /// `MPSImageGuidedFilter`'s window on the grid and its regularization in the log domain (about
    /// half a stop).
    static let guidedFilterDiameter = 5
    static let guidedFilterEpsilon: Float = 1.3e-3

    /// The grid one picture is analysed on: its size, and how many pyramid levels it has.
    struct Grid: Equatable {
        var width: Int
        var height: Int
        /// Pyramid levels, the grid itself the first: enough that the coarsest is about
        /// `coarsestLongEdge` long.
        var levels: Int
        /// The level a region's brightness is read at for the black guard: the one about an
        /// eighth of the analysis size long (32 × 32 pixels of a 4K frame).
        var regionLevel: Int
    }

    /// The analysis grid for a picture of `size`: its long edge `analysisLongEdge`, or the
    /// picture's own when smaller.
    static func grid(for size: CGSize) -> Grid {
        let longEdge = max(size.width, size.height)
        let scale = min(1, analysisLongEdge / longEdge)
        let width = max(1, Int((size.width * scale).rounded(.up)))
        let height = max(1, Int((size.height * scale).rounded(.up)))
        let gridLongEdge = Double(max(width, height))
        let levels = 1 + max(0, Int(log2(gridLongEdge / coarsestLongEdge).rounded(.up)))
        return Grid(width: width, height: height, levels: levels, regionLevel: max(0, levels - 5))
    }

    /// How one run of the stage reads and moves a picture. The sliders' run (`sliders`) works in
    /// display light below the source's peak; the camera rendering's (`camera`, ADR 0074) in the
    /// look's scene light, with the default look's strong strengths and a black guard read through
    /// the look's curve.
    struct Setting: Equatable, Sendable {
        /// log2 of the value at the bottom of the log domain, and the domain's span in stops.
        var logMin: Float
        var logRange: Float
        /// log2 of the peak: a lift never takes a pixel past it.
        var logPeak: Float
        /// Intensity levels K, a multiple of 4.
        var levels: Int
        /// Differences up to about this many stops are detail, kept as they are.
        var sigma: Float
        /// The remap's slope far from a level, one per half of the gain: 1 is no change.
        var betaLift: Float
        var betaDarken: Float
        /// The scales of the lifting and darkening halves.
        var shadows: Float
        var highlights: Float
        /// The luminance coefficients of the picture's primaries.
        var luma: SIMD3<Float>
        var blackGuard: BlackGuard
        /// `MPSImageGuidedFilter`'s regularization, in the log domain's 0…1 units.
        var epsilon: Float

        /// Where the lift starts and where it is full.
        enum BlackGuard: Equatable, Sendable {
            /// In stops below the peak, of the region's own level.
            case stopsBelowPeak(ClosedRange<Float>)
            /// In stops of the display's luminance under its 1000 cd/m² peak, once the region's
            /// level has gone through the camera look's curve at its exposure gain (S4).
            case cameraCurve(CameraCurve, ClosedRange<Float>)
        }

        /// Highlights and Shadows (each −100…100) on a picture whose peak is `peak` (1 for SDR).
        static func sliders(shadows: Double, highlights: Double, peak: Double) -> Setting {
            let logPeak = Float(log2(max(peak, 1)))
            return Setting(
                logMin: logPeak - stopsBelowPeak, logRange: stopsBelowPeak, logPeak: logPeak,
                levels: intensityLevels, sigma: detailStops, betaLift: regionSlope, betaDarken: regionSlope,
                shadows: Float(shadows / 100), highlights: Float(-highlights / 100),
                luma: SIMD3(0.2126, 0.7152, 0.0722), blackGuard: .stopsBelowPeak(LocalContrast.blackGuard),
                epsilon: guidedFilterEpsilon
            )
        }

        /// The kernels' `Params` fields in order, after the footprint the kernel fills in.
        var kernelValues: [Float] {
            let guardMode: Float, guardRange: ClosedRange<Float>, curve: [Float]
            switch blackGuard {
            case let .stopsBelowPeak(range):
                (guardMode, guardRange, curve) = (0, range, [0, 0, 0, 0])
            case let .cameraCurve(cameraCurve, range):
                (guardMode, guardRange, curve) = (1, range, cameraCurve.kernelValues)
            }
            return [logPeak, logMin, logRange, Float(levels), sigma, betaLift, betaDarken, shadows, highlights,
                    guardRange.lowerBound, guardRange.upperBound, guardMode] + curve + [luma.x, luma.y, luma.z]
        }

        /// No gain at all: both halves at no strength, or neither scaled.
        var changesNothing: Bool {
            (shadows == 0 || betaLift >= 1) && (highlights == 0 || betaDarken >= 1)
        }
    }

    /// `image` with the stage applied at `shadows` and `highlights` (each −100…100), `peak` the
    /// source's headroom (1 for SDR). Unchanged when both are 0, and for an empty or infinite
    /// image.
    static func applied(shadows: Double, highlights: Double, peak: Double, to image: CIImage) -> CIImage {
        applied(.sliders(shadows: shadows, highlights: highlights, peak: peak), to: image)
    }

    /// `image` with the stage applied as `setting` says. Unchanged when the setting changes
    /// nothing, and for an empty or infinite image.
    static func applied(_ setting: Setting, to image: CIImage) -> CIImage {
        let extent = image.extent
        guard !setting.changesNothing, !extent.isInfinite, extent.width >= 1, extent.height >= 1 else {
            return image
        }
        guard case let .success(apply) = applyKernel, case .success = LocalContrastAnalysis.pipelines else {
            return image
        }
        let source = extent.integral
        let grid = Self.grid(for: source.size)
        let gridExtent = CGRect(x: 0, y: 0, width: grid.width, height: grid.height)
        let analysed = analysisInput(image.cropped(to: source), source: source)
        let coefficients: CIImage
        do {
            coefficients = try LocalContrastAnalysis.apply(
                withExtent: gridExtent,
                inputs: [analysed],
                arguments: [
                    LocalContrastAnalysis.Key.source: CIVector(cgRect: analysed.extent),
                    LocalContrastAnalysis.Key.grid: [grid.width, grid.height, grid.levels, grid.regionLevel],
                    LocalContrastAnalysis.Key.setting: setting.kernelValues,
                    LocalContrastAnalysis.Key.epsilon: setting.epsilon,
                ]
            )
        } catch {
            OtosLog.rendering.errorOperation("localContrast.analysis", phase: "apply", fields: ["error": String(describing: error)])
            return image
        }
        // Grid coordinates of a source pixel: its offset from the source's origin, scaled.
        let scale = CIVector(x: CGFloat(grid.width) / source.width, y: CGFloat(grid.height) / source.height)
        let origin = CIVector(x: source.minX, y: source.minY)
        let output = apply.apply(
            extent: extent,
            roiCallback: { index, rect in index == 0 ? rect : gridExtent },
            arguments: [image, coefficients.clampedToExtent(), scale, origin, setting.logMin, setting.logRange, setting.logPeak]
        )
        return output ?? image
    }

    /// What the analysis reads: the source itself, or, when it is longer than
    /// `analysisInputLongEdge`, the source scaled down to that, at the origin.
    private static func analysisInput(_ image: CIImage, source: CGRect) -> CIImage {
        let scale = analysisInputLongEdge / max(source.width, source.height)
        guard scale < 1 else { return image }
        let scaled = CIFilter.lanczosScaleTransform()
        scaled.inputImage = image.transformed(by: CGAffineTransform(translationX: -source.minX, y: -source.minY))
        scaled.scale = Float(scale)
        scaled.aspectRatio = 1
        let size = CGRect(x: 0, y: 0, width: (source.width * scale).rounded(.down), height: max(1, (source.height * scale).rounded(.down)))
        return (scaled.outputImage ?? image).cropped(to: size)
    }

    /// The source's peak for `applied`: its content headroom when Core Image reports one above
    /// reference white, else 1 (SDR, or a headroom Core Image does not know).
    static func peak(of image: CIImage) -> Double {
        max(1, Double(image.contentHeadroom))
    }

    /// The apply kernel, compiled once per process on first use; a failure is logged once and the
    /// stage then leaves pictures as they are.
    static let applyKernel: Result<CIKernel, any Error> = {
        let start = ContinuousClock.now
        do {
            let kernels = try CIKernel.kernels(withMetalString: applySource)
            guard let kernel = kernels.first(where: { $0.name == "otosLocalContrastApply" }) else {
                throw LocalContrastError.kernelMissing("otosLocalContrastApply")
            }
            OtosLog.rendering.noticeOperation("localContrast.kernel", phase: "apply", fields: [
                "outcome": "compiled", "ms": "\(DiagnosticsTiming.milliseconds(since: start))",
            ])
            return .success(kernel)
        } catch {
            OtosLog.rendering.errorOperation("localContrast.kernel", phase: "apply", fields: [
                "outcome": "failed", "error": String(describing: error),
            ])
            return .failure(error)
        }
    }()

    /// The guided reconstruction, the peak guard and the gain, per full-resolution pixel. The
    /// coefficients hold, per grid texel, a linear map from log RGB (in the analysis's 0…1
    /// domain) to the gain in stops: `a` in RGB, `b` in alpha.
    static let applySource = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    [[stitchable]] float4 otosLocalContrastApply(coreimage::sampler image, coreimage::sampler coefficients,
                                                 float2 scale, float2 origin, float logMin, float range, float logPeak,
                                                 coreimage::destination dest) {
        float4 pixel = image.sample(image.transform(dest.coord()));
        float4 c = coefficients.sample(coefficients.transform((dest.coord() - origin) * scale));
        float3 u = clamp((log2(max(pixel.rgb, float3(1e-12f))) - logMin) / range, 0.0f, 1.0f);
        float gain = dot(c.rgb, u) + c.a;
        if (gain > 0.0f) {
            // Headroom below the peak, in stops; the lift approaches it and never passes it.
            float brightest = max(pixel.r, max(pixel.g, pixel.b));
            float headroom = max(logPeak - log2(max(brightest, 1e-12f)), 0.0f);
            gain = gain * headroom / (gain + headroom + 1e-6f);
        }
        return float4(pixel.rgb * exp2(gain), pixel.a);
    }
    """
}

nonisolated enum LocalContrastError: Error, Equatable {
    case kernelMissing(String)
    case noMetal
    case unexpectedInput
}

/// The analysis half of `LocalContrast`: from the picture to the grid's guided-filter coefficients.
/// Core Image calls `process` with a Metal command buffer to encode into; every texture it makes is
/// its own call's, so concurrent renders (a video's frames) share only the compiled pipelines.
final nonisolated class LocalContrastAnalysis: CIImageProcessorKernel {
    enum Key {
        static let source = "source"
        static let grid = "grid"
        /// `Setting.kernelValues`.
        static let setting = "setting"
        static let epsilon = "epsilon"
    }

    /// Mirrors the kernels' `Params`.
    struct Params {
        var logPeak: Float
        var logMin: Float
        var logRange: Float
        var levels: Int32
        var sigma: Float
        /// The slope of the pass being encoded: `betaLift` or `betaDarken`.
        var beta: Float
        var shadows: Float
        var highlights: Float
        var blackLo: Float
        var blackHi: Float
        var guardMode: Int32
        var curveGain: Float
        var curveWhite: Float
        var curveInverseShoulder: Float
        var curveToeGrey: Float
        var lumaR: Float
        var lumaG: Float
        var lumaB: Float
        var footprintX: Float
        var footprintY: Float

        /// The parameters `values` (`Setting.kernelValues`) name, for a grid whose texels each
        /// cover `footprint` source pixels; the slope is the lifting half's until a pass sets it.
        init?(_ values: [Float], footprint: (Float, Float)) {
            guard values.count == 19 else { return nil }
            logPeak = values[0]
            logMin = values[1]
            logRange = values[2]
            levels = Int32(values[3])
            sigma = values[4]
            beta = values[5]
            shadows = values[7]
            highlights = values[8]
            blackLo = values[9]
            blackHi = values[10]
            guardMode = Int32(values[11])
            curveGain = values[12]
            curveWhite = values[13]
            curveInverseShoulder = values[14]
            curveToeGrey = values[15]
            lumaR = values[16]
            lumaG = values[17]
            lumaB = values[18]
            footprintX = footprint.0
            footprintY = footprint.1
        }
    }

    /// The compiled compute pipelines, shared by every render: Metal's devices and pipeline
    /// states are `Sendable`.
    struct Pipelines: Sendable {
        let device: any MTLDevice
        let guide: any MTLComputePipelineState
        let remap: any MTLComputePipelineState
        let down: any MTLComputePipelineState
        let top: any MTLComputePipelineState
        let collapse: any MTLComputePipelineState
        let gain: any MTLComputePipelineState
        let delta: any MTLComputePipelineState
    }

    /// Compiled from source once per process on first use, as `LogConversion`'s kernel: a
    /// build-time metallib needs Xcode's separately installed Metal toolchain.
    static let pipelines: Result<Pipelines, any Error> = {
        let start = ContinuousClock.now
        do {
            guard let device = MTLCreateSystemDefaultDevice() else { throw LocalContrastError.noMetal }
            let options = MTLCompileOptions()
            options.languageVersion = .version3_0
            let library = try device.makeLibrary(source: analysisSource, options: options)
            func pipeline(_ name: String) throws -> any MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else { throw LocalContrastError.kernelMissing(name) }
                return try device.makeComputePipelineState(function: function)
            }
            let pipelines = try Pipelines(
                device: device,
                guide: pipeline("otosLCGuide"),
                remap: pipeline("otosLCRemap"),
                down: pipeline("otosLCDown"),
                top: pipeline("otosLCTop"),
                collapse: pipeline("otosLCCollapse"),
                gain: pipeline("otosLCGain"),
                delta: pipeline("otosLCDelta")
            )
            OtosLog.rendering.noticeOperation("localContrast.kernel", phase: "analysis", fields: [
                "outcome": "compiled", "ms": "\(DiagnosticsTiming.milliseconds(since: start))",
            ])
            return .success(pipelines)
        } catch {
            OtosLog.rendering.errorOperation("localContrast.kernel", phase: "analysis", fields: [
                "outcome": "failed", "error": String(describing: error),
            ])
            return .failure(error)
        }
    }()

    /// The kernel only encodes into Core Image's own command buffer, so Core Image need not wait
    /// for its inputs on the CPU first: that wait doubled the cost of a render of many small
    /// pictures, as Auto's fit makes (17 candidates at 128 px: 46 → 23 ms at load 160).
    override class var synchronizeInputs: Bool {
        false
    }

    override class var outputFormat: CIFormat {
        .RGBAf
    }

    override class func formatForInput(at _: Int32) -> CIFormat {
        .RGBAh
    }

    /// The whole input (`LocalContrast.analysisInput`): every grid texel's average covers its
    /// own footprint, and the coarsest levels see the whole frame.
    override class func roi(forInput _: Int32, arguments: [String: Any]?, outputRect _: CGRect) -> CGRect {
        (arguments?[Key.source] as? CIVector)?.cgRectValue ?? .null
    }

    /// A failure leaves Core Image without the coefficients, so the frame does not render; it is
    /// logged here, where its cause is known.
    override class func process(
        with inputs: [any CIImageProcessorInput]?,
        arguments: [String: Any]?,
        output: any CIImageProcessorOutput
    ) throws {
        do {
            try encode(inputs, arguments, output)
        } catch {
            OtosLog.rendering.errorOperation("localContrast.analysis", phase: "process", fields: [
                "error": String(describing: error), "region": "\(output.region)",
            ])
            throw error
        }
    }

    private static func encode(
        _ inputs: [any CIImageProcessorInput]?,
        _ arguments: [String: Any]?,
        _ output: any CIImageProcessorOutput
    ) throws {
        let pipelines = try pipelines.get()
        guard let input = inputs?.first, let source = input.metalTexture,
              let commandBuffer = output.metalCommandBuffer, let target = output.metalTexture,
              let arguments,
              let gridValues = arguments[Key.grid] as? [Int], gridValues.count == 4,
              let values = arguments[Key.setting] as? [Float], values.count == 19,
              let epsilon = arguments[Key.epsilon] as? Float
        else {
            throw LocalContrastError.unexpectedInput
        }
        let device = pipelines.device
        // The pipelines are the system default device's; Core Image renders on it here.
        guard commandBuffer.device.registryID == device.registryID else {
            throw LocalContrastError.unexpectedInput
        }
        let grid = LocalContrast.Grid(width: gridValues[0], height: gridValues[1], levels: gridValues[2], regionLevel: gridValues[3])
        let width = grid.width, height = grid.height
        guard var params = Params(values, footprint: (Float(source.width) / Float(width), Float(source.height) / Float(height))) else {
            throw LocalContrastError.unexpectedInput
        }
        let betaDarken = values[6]

        let pyramid = try Pyramid(device: device, grid: grid, intensityLevels: Int(params.levels))
        let darken = params.beta == betaDarken ? nil : try Pyramid(device: device, grid: grid, intensityLevels: Int(params.levels))
        let guide = try Pyramid.texture(device, .rgba16Float, width, height)
        let gain = try Pyramid.texture(device, .r32Float, width, height)
        // The apply kernel's region of interest is the whole grid, so Core Image asks for all of
        // it, in the format `outputFormat` names.
        guard output.region == CGRect(x: 0, y: 0, width: width, height: height), target.pixelFormat == .rgba32Float else {
            throw LocalContrastError.unexpectedInput
        }

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw LocalContrastError.noMetal }
        encodeGuide(encoder, pipelines, source: source, guide: guide, params: &params)
        encodePyramid(encoder, pipelines, guide: guide, pyramid: pyramid, params: &params)
        if let darken {
            params.beta = betaDarken
            encodePyramid(encoder, pipelines, guide: guide, pyramid: darken, params: &params)
        }
        let darkened = darken ?? pyramid
        dispatch(
            encoder, pipelines.gain,
            [pyramid.collapsed[0], pyramid.gaussian[0], pyramid.gaussian[grid.regionLevel], darkened.collapsed[0], gain],
            (width, height), &params
        )
        encoder.endEncoding()

        // A fresh filter per call: an MPS kernel is not to be encoded from two threads at once.
        let regression = MPSImageGuidedFilter(device: device, kernelDiameter: LocalContrast.guidedFilterDiameter)
        regression.epsilon = epsilon
        regression.encodeRegression(
            to: commandBuffer,
            sourceTexture: gain,
            guidanceTexture: guide,
            weightsTexture: nil,
            destinationCoefficientsTexture: target
        )
    }

    /// The planner's reading (`CameraRenderingPlanner`, ADR 0074): for a grid of log-domain
    /// luminances `guide` (row-major, `grid.width` × `grid.height`, each in the setting's 0…1
    /// domain), the raw gain in stops at each strength in `betas` — no scale, guard or peak
    /// guard — and each texel's region level, log2 of the working space. The same kernels as a
    /// render's analysis, so a plan reads the gain the frames will get. Blocking: it waits for
    /// the GPU, so it runs on its caller's queue, never the cooperative pool.
    /// The planner's command queue, made once: a plan analyses some sixty grids.
    static let plannerQueue: (any MTLCommandQueue)? = (try? pipelines.get())?.device.makeCommandQueue()

    static func deltas(
        guide values: [Float], grid: LocalContrast.Grid, setting: LocalContrast.Setting, betas: [Float]
    ) throws -> (deltas: [[Float]], region: [Float]) {
        let pipelines = try pipelines.get()
        let device = pipelines.device
        let count = grid.width * grid.height
        guard values.count == count, let queue = plannerQueue, var params = Params(setting.kernelValues, footprint: (1, 1)) else {
            throw LocalContrastError.unexpectedInput
        }
        let guide = try Pyramid.texture(device, .rgba16Float, grid.width, grid.height, storage: .shared)
        // The value in all four channels, as half floats: vectorized, as a plan uploads some
        // sixty grids of half a million texels.
        var interleaved = [Float](repeating: 0, count: count * 4)
        var zero: Float = 0
        interleaved.withUnsafeMutableBufferPointer { target in
            for channel in 0 ..< 4 {
                vDSP_vsadd(values, 1, &zero, target.baseAddress! + channel, 4, vDSP_Length(count))
            }
        }
        var halves = [UInt16](repeating: 0, count: count * 4)
        interleaved.withUnsafeMutableBufferPointer { source in
            halves.withUnsafeMutableBufferPointer { target in
                var from = vImage_Buffer(data: source.baseAddress!, height: 1, width: vImagePixelCount(count * 4), rowBytes: count * 16)
                var to = vImage_Buffer(data: target.baseAddress!, height: 1, width: vImagePixelCount(count * 4), rowBytes: count * 8)
                _ = vImageConvert_PlanarFtoPlanar16F(&from, &to, vImage_Flags(kvImageNoFlags))
            }
        }
        halves.withUnsafeBytes { bytes in
            guide.replace(
                region: MTLRegionMake2D(0, 0, grid.width, grid.height), mipmapLevel: 0,
                withBytes: bytes.baseAddress!, bytesPerRow: grid.width * 8
            )
        }
        var deltas: [[Float]] = []
        var region: [Float] = []
        for beta in betas {
            let pyramid = try Pyramid(device: device, grid: grid, intensityLevels: setting.levels)
            let output = try Pyramid.texture(device, .rg32Float, grid.width, grid.height, storage: .shared)
            guard let commandBuffer = queue.makeCommandBuffer(), let encoder = commandBuffer.makeComputeCommandEncoder() else {
                throw LocalContrastError.noMetal
            }
            params.beta = beta
            encodePyramid(encoder, pipelines, guide: guide, pyramid: pyramid, params: &params)
            dispatch(
                encoder, pipelines.delta, [pyramid.collapsed[0], pyramid.gaussian[0], pyramid.gaussian[grid.regionLevel], output],
                (grid.width, grid.height), &params
            )
            encoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error {
                throw error
            }
            var pairs = [Float](repeating: 0, count: grid.width * grid.height * 2)
            pairs.withUnsafeMutableBytes { bytes in
                output.getBytes(
                    bytes.baseAddress!, bytesPerRow: grid.width * 8,
                    from: MTLRegionMake2D(0, 0, grid.width, grid.height), mipmapLevel: 0
                )
            }
            var delta = [Float](repeating: 0, count: count)
            vDSP_vsadd(pairs, 2, &zero, &delta, 1, vDSP_Length(count))
            deltas.append(delta)
            if region.isEmpty {
                region = [Float](repeating: 0, count: count)
                pairs.withUnsafeBufferPointer { source in
                    vDSP_vsadd(source.baseAddress! + 1, 2, &zero, &region, 1, vDSP_Length(count))
                }
            }
        }
        return (deltas, region)
    }

    /// One local Laplacian pyramid's textures on `grid`: the K remapped copies (four to a slice),
    /// the input's Gaussian pyramid, and the collapsed output.
    struct Pyramid {
        var remapped: [any MTLTexture] = []
        var gaussian: [any MTLTexture] = []
        var collapsed: [any MTLTexture] = []

        init(device: any MTLDevice, grid: LocalContrast.Grid, intensityLevels: Int) throws {
            var levelWidth = grid.width, levelHeight = grid.height
            for _ in 0 ..< grid.levels {
                try remapped.append(Self.texture(device, .rgba16Float, levelWidth, levelHeight, slices: intensityLevels / 4))
                try gaussian.append(Self.texture(device, .r32Float, levelWidth, levelHeight))
                try collapsed.append(Self.texture(device, .r32Float, levelWidth, levelHeight))
                levelWidth = (levelWidth + 1) / 2
                levelHeight = (levelHeight + 1) / 2
            }
        }

        static func texture(
            _ device: any MTLDevice, _ format: MTLPixelFormat, _ width: Int, _ height: Int, slices: Int = 0,
            storage: MTLStorageMode = .private
        ) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            if slices > 0 {
                descriptor.textureType = .type2DArray
                descriptor.arrayLength = slices
            }
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = storage
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw LocalContrastError.noMetal }
            return texture
        }
    }

    static func dispatch(
        _ encoder: any MTLComputeCommandEncoder, _ pipeline: any MTLComputePipelineState,
        _ textures: [any MTLTexture], _ size: (Int, Int), _ params: inout Params
    ) {
        encoder.setComputePipelineState(pipeline)
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(texture, index: index)
        }
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        let threadWidth = pipeline.threadExecutionWidth
        let threadHeight = max(1, min(8, pipeline.maxTotalThreadsPerThreadgroup / threadWidth))
        encoder.dispatchThreads(
            MTLSize(width: size.0, height: size.1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: threadWidth, height: threadHeight, depth: 1)
        )
    }

    static func encodeGuide(
        _ encoder: any MTLComputeCommandEncoder, _ pipelines: Pipelines,
        source: any MTLTexture, guide: any MTLTexture, params: inout Params
    ) {
        dispatch(encoder, pipelines.guide, [source, guide], (guide.width, guide.height), &params)
    }

    /// The remap, the Gaussian pyramids, the compressed top and the collapse, at `params.beta`.
    static func encodePyramid(
        _ encoder: any MTLComputeCommandEncoder, _ pipelines: Pipelines,
        guide: any MTLTexture, pyramid: Pyramid, params: inout Params
    ) {
        func size(_ texture: any MTLTexture) -> (Int, Int) {
            (texture.width, texture.height)
        }
        let levels = pyramid.gaussian.count
        dispatch(encoder, pipelines.remap, [guide, pyramid.remapped[0], pyramid.gaussian[0]], size(guide), &params)
        for level in 1 ..< levels {
            dispatch(
                encoder, pipelines.down,
                [pyramid.remapped[level - 1], pyramid.gaussian[level - 1], pyramid.remapped[level], pyramid.gaussian[level]],
                size(pyramid.gaussian[level]), &params
            )
        }
        let top = levels - 1
        dispatch(encoder, pipelines.top, [pyramid.remapped[top], pyramid.gaussian[top], pyramid.collapsed[top]], size(pyramid.collapsed[top]), &params)
        for level in stride(from: levels - 2, through: 0, by: -1) {
            dispatch(
                encoder, pipelines.collapse,
                [pyramid.remapped[level], pyramid.remapped[level + 1], pyramid.gaussian[level], pyramid.collapsed[level + 1], pyramid.collapsed[level]],
                size(pyramid.collapsed[level]), &params
            )
        }
    }

    /// The analysis kernels. The local Laplacian part (`otosLCRemap`, `otosLCDown`, `otosLCTop`,
    /// `otosLCCollapse`) is a port of Halide's apps/local_laplacian (MIT License, Copyright (c)
    /// 2012-2020 MIT CSAIL, Google, Facebook, Adobe, NVIDIA CORPORATION, and other contributors;
    /// `OtosKit/Resources/Licenses/Halide-LICENSE.txt`): the K-level processed Gaussian pyramid, its
    /// Laplacian, the output Laplacian interpolated between the two levels bracketing the input's
    /// Gaussian value, and the [1 3 3 1] downsample and bilinear upsample. Otos changes the remap to
    /// an HDR one on log luminance and compresses the coarsest level too.
    static let analysisSource = """
    // The local Laplacian kernels port Halide's apps/local_laplacian, MIT License,
    // Copyright (c) 2012-2020 MIT CSAIL, Google, Facebook, Adobe, NVIDIA CORPORATION, and other
    // contributors (https://github.com/halide/Halide).
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        float logPeak;    // log2 of the peak, in the working space's units
        float logMin;     // stops relative to the peak at u = 0
        float logRange;   // stops spanned by u in [0, 1]
        int levels;       // intensity levels K, a multiple of 4
        float sigma;      // detail scale in stops
        float beta;       // slope for differences much larger than sigma
        float shadows;    // scale of the lifting half of the gain
        float highlights; // scale of the darkening half of the gain
        float blackLo;    // where the lift is zero (see guardMode)
        float blackHi;    // where the lift is full
        int guardMode;    // 0: the region's stops below the peak; 1: through the camera curve
        float curveGain;  // the camera curve (CameraCurve) for guardMode 1
        float curveWhite;
        float curveInvShoulder;
        float curveToeGrey;
        float lumaR;      // the luminance coefficients of the picture's primaries
        float lumaG;
        float lumaB;
        float footprintX; // source pixels per grid texel
        float footprintY;
    };

    \(CameraCurve.metalSource)

    constexpr sampler linClamp(coord::normalized, address::clamp_to_edge, filter::linear);

    inline float toU(float v, constant Params& P) {
        return clamp((log2(max(v, 1e-12f)) - P.logMin) / P.logRange, 0.0f, 1.0f);
    }

    // The grid: each texel the mean over its footprint of u(R), u(G), u(B) and u(Y). A mean of
    // logarithms is a geometric mean, so a small specular does not dominate its texel.
    kernel void otosLCGuide(texture2d<float> source [[texture(0)]], texture2d<float, access::write> guide [[texture(1)]],
                            constant Params& P [[buffer(0)]], uint2 q [[thread_position_in_grid]]) {
        if (q.x >= guide.get_width() || q.y >= guide.get_height()) return;
        uint w = source.get_width(), h = source.get_height();
        uint x0 = min(uint(float(q.x) * P.footprintX), w - 1);
        uint x1 = clamp(uint(ceil(float(q.x + 1) * P.footprintX)), x0 + 1, w);
        uint y0 = min(uint(float(q.y) * P.footprintY), h - 1);
        uint y1 = clamp(uint(ceil(float(q.y + 1) * P.footprintY)), y0 + 1, h);
        float4 acc = 0;
        for (uint y = y0; y < y1; y++) {
            for (uint x = x0; x < x1; x++) {
                float3 rgb = source.read(uint2(x, y)).rgb;
                acc += float4(toU(rgb.r, P), toU(rgb.g, P), toU(rgb.b, P), toU(dot(float3(P.lumaR, P.lumaG, P.lumaB), rgb), P));
            }
        }
        guide.write(acc / float((x1 - x0) * (y1 - y0)), q);
    }

    // The remap in stops: slope 1 near the level (detail kept), beta far from it (regions
    // pulled together). Smooth, odd and increasing.
    inline float remapStops(float d, constant Params& P) {
        return P.beta * d + (1.0f - P.beta) * P.sigma * tanh(d / P.sigma);
    }

    kernel void otosLCRemap(texture2d<float> guide [[texture(0)]],
                            texture2d_array<half, access::write> g0 [[texture(1)]],
                            texture2d<float, access::write> in0 [[texture(2)]],
                            constant Params& P [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= in0.get_width() || p.y >= in0.get_height()) return;
        float g = guide.read(p).a;
        in0.write(float4(g), p);
        float inv = 1.0f / float(P.levels - 1);
        for (int s = 0; s < P.levels / 4; s++) {
            half4 v;
            for (int c = 0; c < 4; c++) {
                float lev = float(s * 4 + c) * inv;
                float d = (g - lev) * P.logRange;
                v[c] = half(lev + remapStops(d, P) / P.logRange);
            }
            g0.write(v, p, s);
        }
    }

    // The [1 3 3 1]/8 separable downsample with repeated edges, as four bilinear taps.
    inline float2 downTap(uint2 o, uint i, float2 fineSize) {
        float2 off = float2((i & 1) ? 1.75f : 0.25f, (i & 2) ? 1.75f : 0.25f);
        return (float2(o) * 2.0f + off) / fineSize;
    }

    kernel void otosLCDown(texture2d_array<half> gF [[texture(0)]], texture2d<float> inF [[texture(1)]],
                           texture2d_array<half, access::write> gC [[texture(2)]],
                           texture2d<float, access::write> inC [[texture(3)]],
                           constant Params& P [[buffer(0)]], uint2 o [[thread_position_in_grid]]) {
        if (o.x >= inC.get_width() || o.y >= inC.get_height()) return;
        float2 fs = float2(inF.get_width(), inF.get_height());
        float a = 0;
        for (uint i = 0; i < 4; i++) a += inF.sample(linClamp, downTap(o, i, fs)).r;
        inC.write(float4(a * 0.25f), o);
        for (int s = 0; s < P.levels / 4; s++) {
            float4 v = 0;
            for (uint i = 0; i < 4; i++) v += float4(gF.sample(linClamp, downTap(o, i, fs), s));
            gC.write(half4(v * 0.25f), o, s);
        }
    }

    inline float levelPick(texture2d_array<half> g, uint2 p, int li, float lf) {
        half4 a = g.read(p, li / 4), b = g.read(p, (li + 1) / 4);
        return mix(float(a[li % 4]), float(b[(li + 1) % 4]), lf);
    }

    inline float levelPickUp(texture2d_array<half> g, float2 uv, int li, float lf) {
        half4 a = g.sample(linClamp, uv, li / 4), b = g.sample(linClamp, uv, (li + 1) / 4);
        return mix(float(a[li % 4]), float(b[(li + 1) % 4]), lf);
    }

    // The coarsest level. Halide keeps it as it is; here it is also compressed about the frame's
    // log-mean with the same remap, so a uniform region far from an edge gets a uniform gain.
    kernel void otosLCTop(texture2d_array<half> g [[texture(0)]], texture2d<float> in [[texture(1)]],
                          texture2d<float, access::write> out [[texture(2)]],
                          constant Params& P [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= out.get_width() || p.y >= out.get_height()) return;
        float level = in.read(p).r * float(P.levels - 1);
        int li = clamp(int(level), 0, P.levels - 2);
        float v = levelPick(g, p, li, level - float(li));
        float m = 0;
        for (uint y = 0; y < in.get_height(); y++) {
            for (uint x = 0; x < in.get_width(); x++) m += in.read(uint2(x, y)).r;
        }
        m /= float(in.get_width() * in.get_height());
        float u = in.read(p).r;
        v = v - u + m + remapStops((u - m) * P.logRange, P) / P.logRange;
        out.write(float4(v), p);
    }

    // outG[j] = up(outG[j+1]) + lerp_k(g[j] - up(g[j+1])) at the input's level.
    kernel void otosLCCollapse(texture2d_array<half> gF [[texture(0)]], texture2d_array<half> gC [[texture(1)]],
                               texture2d<float> inF [[texture(2)]], texture2d<float> outC [[texture(3)]],
                               texture2d<float, access::write> outF [[texture(4)]],
                               constant Params& P [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= outF.get_width() || p.y >= outF.get_height()) return;
        float2 uv = (float2(p) + 0.5f) / float2(outF.get_width(), outF.get_height());
        float level = inF.read(p).r * float(P.levels - 1);
        int li = clamp(int(level), 0, P.levels - 2);
        float lf = level - float(li);
        float lap = levelPick(gF, p, li, lf) - levelPickUp(gC, uv, li, lf);
        outF.write(float4(outC.sample(linClamp, uv).r + lap), p);
    }

    // The black guard: 0 where the region is at the noise floor, 1 where it is clear of it.
    // `region` is the region's level, log2 of the working space.
    inline float blackGuard(float region, constant Params& P) {
        if (P.guardMode == 1) {
            float v = otosCameraCurve(exp2(region), P.curveGain, P.curveWhite, P.curveInvShoulder, P.curveToeGrey);
            return smoothstep(P.blackLo, P.blackHi, 1.2f * log2(max(v, 1e-12f) / 3.74f));
        }
        return smoothstep(P.blackLo, P.blackHi, region - P.logPeak);
    }

    // The gain in stops: the filter's output less its input, its lifting half (from the pyramid
    // at the lifting strength) scaled by Shadows and the black guard, its darkening half (from
    // the pyramid at the darkening strength, the same one when the strengths agree) by Highlights.
    kernel void otosLCGain(texture2d<float> outLift [[texture(0)]], texture2d<float> in0 [[texture(1)]],
                           texture2d<float> inRegion [[texture(2)]], texture2d<float> outDarken [[texture(3)]],
                           texture2d<float, access::write> gain [[texture(4)]],
                           constant Params& P [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= gain.get_width() || p.y >= gain.get_height()) return;
        float u = in0.read(p).r;
        float lift = (outLift.read(p).r - u) * P.logRange;
        float darken = (outDarken.read(p).r - u) * P.logRange;
        float2 uv = (float2(p) + 0.5f) / float2(gain.get_width(), gain.get_height());
        float region = inRegion.sample(linClamp, uv).r * P.logRange + P.logMin;
        gain.write(float4(max(lift, 0.0f) * P.shadows * blackGuard(region, P) + min(darken, 0.0f) * P.highlights), p);
    }

    // The planner's reading of one pyramid: the raw gain in stops and the region's level, log2 of
    // the working space, per grid texel.
    kernel void otosLCDelta(texture2d<float> out0 [[texture(0)]], texture2d<float> in0 [[texture(1)]],
                            texture2d<float> inRegion [[texture(2)]], texture2d<float, access::write> delta [[texture(3)]],
                            constant Params& P [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= delta.get_width() || p.y >= delta.get_height()) return;
        float u = in0.read(p).r;
        float2 uv = (float2(p) + 0.5f) / float2(delta.get_width(), delta.get_height());
        float region = inRegion.sample(linClamp, uv).r * P.logRange + P.logMin;
        delta.write(float4((out0.read(p).r - u) * P.logRange, region, 0.0f, 0.0f), p);
    }
    """
}
