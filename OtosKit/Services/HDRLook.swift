import CoreImage
import Foundation
import OSLog

/// HDR look guide (ADR 0087, `docs/research/2026-12-16-iphone-hdr-look.md`)
///
/// How much brighter each part of a photo is in HDR than in the SDR picture Otos shows of it,
/// in stops, as the gray image a `GainMap` is rendered from: its own HDR over that picture
/// (`recorded`). A file that is HDR itself says what its HDR is, whoever made it — a phone's gain
/// map, a camera's HLG HEIF, a PQ picture. A RAW's is Apple's own rendering of it with the light
/// above white kept (`extendedRangeAmount`), which adds nothing below the highlights.
///
/// It acts on luminance and scales R, G and B alike, so HDR never shifts a hue. Values are in
/// Core Image's linear working space with 1.0 at reference white, as `LuminanceCurve`'s are.
nonisolated enum HDRLook {
    /// The most a file's HDR is taken to reach, over reference white, when the file names none.
    static let headroom: Float = 4.6
    /// `CIRAWFilter.extendedDynamicRangeAmount` for the highlights above white: 1 keeps Apple's
    /// own rendering of them, 2 pushes them further.
    static let extendedRangeAmount: Float = 1
    /// The tones of a RAW's SDR picture, by its brightest channel, under which it has no light
    /// above white. The decoder keeps its highlights out of tones this dark, even with Highlights
    /// at -100; but it corrects the lens in each develop by itself, so the two may sit a pixel
    /// apart, and a dark leaf is then compared with the bright rock beside it
    /// (`docs/research/2026-12-23-raw-hdr-default.md`).
    static let rawDark: ClosedRange<Float> = 0.1 ... 0.25

    /// The gain of `hdr`, the photo's own HDR, over `sdr`, the picture shown of it, 0…1 over
    /// `headroom`'s stops. A part darker in HDR than in SDR has no gain, nor has one darker in
    /// SDR than `dark`, in full from its upper bound on. Nil when the kernel does not compile.
    static func recorded(sdr: CIImage, hdr: CIImage, headroom: Float, dark: ClosedRange<Float>? = nil) -> CIImage? {
        guard case let .success(kernels) = kernels else { return nil }
        // Below any color, so everything is lit.
        let dark = dark ?? -2 ... -1
        return kernels.recorded.apply(extent: sdr.extent, arguments: [
            sdr, hdr, log2(headroom), CIVector(x: CGFloat(dark.lowerBound), y: CGFloat(dark.upperBound)),
        ])
    }

    /// `sdr` with `gain` (a map's image over it) multiplied out: the HDR picture.
    static func applied(_ gain: CIImage, stops: Float, to sdr: CIImage) -> CIImage? {
        guard case let .success(kernels) = kernels else { return nil }
        return kernels.applied.apply(extent: sdr.extent, arguments: [sdr, gain, stops])
    }

    struct Kernels {
        let recorded: CIColorKernel
        let applied: CIColorKernel
    }

    /// Compiled once per process on first use; a failure is logged once, and photos are then SDR.
    static let kernels: Result<Kernels, any Error> = {
        let start = ContinuousClock.now
        do {
            let kernels = try Kernels(
                recorded: MetalKernel.compiled(from: recordedSource),
                applied: MetalKernel.compiled(from: appliedSource)
            )
            OtosLog.rendering.noticeOperation("hdrLook.kernel", phase: "compiled", fields: [
                "ms": "\(DiagnosticsTiming.milliseconds(since: start))",
            ])
            return .success(kernels)
        } catch {
            OtosLog.rendering.errorOperation("hdrLook.kernel", phase: "failed", fields: ["error": String(describing: error)])
            return .failure(error)
        }
    }()

    private static let luminanceSource = """
    static float luminance(float3 c) { return max(dot(c, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f); }

    """

    private static let recordedSource = MetalKernel.header + luminanceSource + """
    [[stitchable]] float4 otosHDRRecorded(coreimage::sample_t sdr, coreimage::sample_t hdr, float stops,
                                           float2 dark) {
        // The floor keeps noise at black from reading as a gain.
        float gain = log2((luminance(hdr.rgb) + 1e-3f) / (luminance(sdr.rgb) + 1e-3f)) / stops;
        gain *= smoothstep(dark.x, dark.y, max(sdr.r, max(sdr.g, sdr.b)));
        return float4(float3(clamp(gain, 0.0f, 1.0f)), 1.0f);
    }
    """

    private static let appliedSource = MetalKernel.header + """
    [[stitchable]] float4 otosHDRApplied(coreimage::sample_t sdr, coreimage::sample_t gain, float stops) {
        return float4(sdr.rgb * exp2(clamp(gain.r, 0.0f, 1.0f) * stops), sdr.a);
    }
    """
}
