import CoreImage
import Foundation
import OSLog

/// HDR look guide (ADR 0087, `docs/research/2026-12-16-iphone-hdr-look.md`)
///
/// How much brighter each part of a photo is in HDR than in the SDR picture Otos shows of it,
/// in stops, as the gray image a `GainMap` is rendered from. Two kinds of photo have an answer:
///
/// - **A RAW** (`developed`): the iPhone's look. The camera recorded light above SDR's white but
///   not how to show it, so the look says: every tone is lifted by the curve iPhone 18 Pro
///   photos are, a quarter stop in the shadows and a stop at white, and a highlight the decoder
///   holds above white is shown there when that is brighter still. Past 2.5 times white the
///   result bends toward 4.6, the most it reaches. The owner chose it by eye over the decoder's
///   own HDR, which lifts nothing below the highlights.
/// - **A file that is HDR itself** (`recorded`): what the file says, whoever made it — a phone's
///   gain map, a camera's HLG HEIF, a PQ picture. Its own HDR over the picture Otos shows of it.
///
/// Both act on luminance and scale R, G and B alike, so HDR never shifts a hue. Values are in
/// Core Image's linear working space with 1.0 at reference white, as `LuminanceCurve`'s are.
nonisolated enum HDRLook {
    /// The stops each tone of the SDR picture is lifted by, at sRGB-encoded tones 0.05, 0.15 …
    /// 0.95: the median of 139 iPhone 18 Pro main camera photos.
    static let liftStops: [Float] = [0.026, 0.148, 0.257, 0.382, 0.475, 0.525, 0.574, 0.643, 0.783, 0.978]
    /// Where the result begins to bend, and the most it reaches, over reference white.
    static let knee: Float = 2.5
    static let headroom: Float = 4.6
    /// `CIRAWFilter.extendedDynamicRangeAmount` for the highlights above white: 1 keeps Apple's
    /// own rendering of them, 2 pushes them further.
    static let extendedRangeAmount: Float = 1

    /// The gain of a RAW's `sdr` picture, 0…1 over `headroom`'s stops: `extended` is the same
    /// develop, edited and framed the same, holding its highlights above white. Nil when the
    /// kernel does not compile.
    static func developed(sdr: CIImage, extended: CIImage) -> CIImage? {
        guard case let .success(kernels) = kernels else { return nil }
        let lift = liftStops
        return kernels.developed.apply(extent: sdr.extent, arguments: [
            sdr, extended,
            CIVector(x: CGFloat(lift[0]), y: CGFloat(lift[1]), z: CGFloat(lift[2]), w: CGFloat(lift[3])),
            CIVector(x: CGFloat(lift[4]), y: CGFloat(lift[5]), z: CGFloat(lift[6]), w: CGFloat(lift[7])),
            CIVector(x: CGFloat(lift[8]), y: CGFloat(lift[9])),
            knee, headroom,
        ])
    }

    /// The gain of `hdr`, a file's own HDR, over `sdr`, the picture shown of it, 0…1 over
    /// `headroom`'s stops. A part darker in HDR than in SDR has no gain. Nil when the kernel does
    /// not compile.
    static func recorded(sdr: CIImage, hdr: CIImage, headroom: Float) -> CIImage? {
        guard case let .success(kernels) = kernels else { return nil }
        return kernels.recorded.apply(extent: sdr.extent, arguments: [sdr, hdr, log2(headroom)])
    }

    /// `sdr` with `gain` (a map's image over it) multiplied out: the HDR picture.
    static func applied(_ gain: CIImage, stops: Float, to sdr: CIImage) -> CIImage? {
        guard case let .success(kernels) = kernels else { return nil }
        return kernels.applied.apply(extent: sdr.extent, arguments: [sdr, gain, stops])
    }

    struct Kernels {
        let developed: CIColorKernel
        let recorded: CIColorKernel
        let applied: CIColorKernel
    }

    /// Compiled once per process on first use; a failure is logged once, and photos are then SDR.
    static let kernels: Result<Kernels, any Error> = {
        let start = ContinuousClock.now
        do {
            let compiled = try CIKernel.kernels(withMetalString: source)
            func kernel(_ name: String) throws -> CIColorKernel {
                guard let kernel = compiled.first(where: { $0.name == name }) as? CIColorKernel else {
                    throw HDRLookError.kernelMissing(name)
                }
                return kernel
            }
            let kernels = try Kernels(
                developed: kernel("otosHDRDeveloped"), recorded: kernel("otosHDRRecorded"), applied: kernel("otosHDRApplied")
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

    private static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    static float luminance(float3 c) { return max(dot(c, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f); }
    static float encoded(float v) { return v <= 0.0031308f ? v * 12.92f : 1.055f * pow(v, 1.0f / 2.4f) - 0.055f; }

    [[stitchable]] float4 otosHDRDeveloped(coreimage::sample_t sdr, coreimage::sample_t extended,
                                           float4 a, float4 b, float2 c, float knee, float headroom) {
        float lift[10] = { a.x, a.y, a.z, a.w, b.x, b.y, b.z, b.w, c.x, c.y };
        float y = luminance(sdr.rgb);
        float x = clamp(encoded(min(y, 1.0f)) * 10.0f - 0.5f, 0.0f, 9.0f);
        int i = min(int(x), 8);
        float lifted = y * exp2(mix(lift[i], lift[i + 1], x - float(i)));
        float hdr = max(luminance(extended.rgb), lifted);
        if (hdr > knee) hdr = knee + (headroom - knee) * (1.0f - exp(-(hdr - knee) / (headroom - knee)));
        float gain = y > 1e-5f ? log2(hdr / y) / log2(headroom) : 0.0f;
        return float4(float3(clamp(gain, 0.0f, 1.0f)), 1.0f);
    }

    [[stitchable]] float4 otosHDRRecorded(coreimage::sample_t sdr, coreimage::sample_t hdr, float stops) {
        // The floor keeps noise at black from reading as a gain.
        float gain = log2((luminance(hdr.rgb) + 1e-3f) / (luminance(sdr.rgb) + 1e-3f)) / stops;
        return float4(float3(clamp(gain, 0.0f, 1.0f)), 1.0f);
    }

    [[stitchable]] float4 otosHDRApplied(coreimage::sample_t sdr, coreimage::sample_t gain, float stops) {
        return float4(sdr.rgb * exp2(clamp(gain.r, 0.0f, 1.0f) * stops), sdr.a);
    }
    """
}

nonisolated enum HDRLookError: Error, Equatable {
    case kernelMissing(String)
}
