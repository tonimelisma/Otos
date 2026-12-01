import CoreImage
import Foundation
import OSLog

/// Luminance curve guide (ADR 0076, issue #15)
///
/// Contrast, and Exposure on an HDR picture, are one curve on luminance in stops about mid grey,
/// which keeps black at black and the picture's white on its peak, as the camera look the owner
/// judged does (`docs/research/2026-11-30-default-look-for-camera-hlg.md`, S3) and as Lightroom's
/// and iPhone's Contrast keep black and white in place:
/// - **Contrast** is the slope at grey, s = 1 + contrast / 200 (0.5…1.5): darker tones fall by
///   s stops per stop, brighter ones rise, and the rise bends so the white lands exactly on the
///   peak (a soft shoulder for s > 1, an expansion for s < 1, linear in stops beyond the white).
/// - **Exposure on HDR** (a picture whose peak is above reference white) is a gain whose white
///   lands on the peak, not past it: tones up to grey move by the gain, brighter ones by less.
///   A darkening is the gain alone. SDR Exposure is the plain gain (`CIExposureAdjust`).
///
/// Values are Core Image's linear working space with 1.0 at reference white. Grey is 18 % of
/// reference white for SDR and BT.2408's 26 cd/m² of 203 for HDR (Core Image decodes HLG and PQ
/// to display light). The curve acts on BT.709 luminance and scales R, G and B alike, so hue and
/// chromaticity stay; a colour whose brightest channel would pass the peak is moved toward its
/// luminance until it fits (gamut compression at the peak), so nothing clips to a hue shift.
nonisolated enum LuminanceCurve {
    /// Mid grey for an SDR picture, and for HDR (BT.2408: 26 of 203 cd/m²).
    static let sdrGrey = 0.18
    static let hdrGrey = 26.0 / 203

    /// The slope at grey for a Contrast value.
    static func slope(contrast: Double) -> Double {
        1 + contrast / 200
    }

    /// The grey a picture whose peak is `peak` is pivoted at.
    static func grey(peak: Double) -> Double {
        peak > 1 ? hdrGrey : sdrGrey
    }

    /// `image` with a gain of `gainStops` and a slope `slope` at grey, its white kept on `peak`
    /// (1 for SDR). Unchanged with no gain and slope 1, and for an empty or infinite image.
    static func applied(gainStops: Double, slope: Double, peak: Double, to image: CIImage) -> CIImage {
        guard gainStops != 0 || slope != 1, !image.extent.isInfinite, !image.extent.isEmpty else {
            return image
        }
        guard case let .success(kernel) = Self.kernel else {
            return image
        }
        let curve = Curve(gainStops: gainStops, slope: slope, grey: grey(peak: peak), peak: peak)
        return kernel.apply(extent: image.extent, arguments: [image] + curve.kernelArguments) ?? image
    }

    /// The curve's numbers, in log2 stops from grey: one definition the kernel and a test read.
    struct Curve: Equatable {
        let gainStops: Double
        let slope: Double
        let grey: Double
        let peak: Double

        /// The white's stops over grey.
        var whiteStops: Double {
            log2(peak / grey)
        }

        /// The gain's shoulder: `x / (1 + x·a)` above grey puts the white plus the gain on the white.
        var gainShoulder: Double {
            gainStops > 0 ? gainStops / (whiteStops * (whiteStops + gainStops)) : 0
        }

        /// The slope's bend above grey: a shoulder (s > 1) or an expansion (s < 1) that puts the
        /// white on the white.
        var slopeBend: Double {
            (slope - 1) / (slope * whiteStops)
        }

        /// Stops out for stops `x` from grey in.
        func callAsFunction(_ x: Double) -> Double {
            var y = x + gainStops
            if y > 0, gainStops > 0 {
                y /= 1 + y * gainShoulder
            }
            guard y > 0 else { return slope * y }
            let sy = slope * min(y, whiteStops)
            let bent = sy / (1 + sy * slopeBend)
            // Past the white, on in a straight line at the bend's slope there.
            let end = slope / pow(1 + slope * whiteStops * slopeBend, 2)
            return y <= whiteStops ? bent : bent + (y - whiteStops) * end
        }

        var kernelArguments: [Any] {
            [Float(gainStops), Float(gainShoulder), Float(slope), Float(slopeBend), Float(whiteStops), Float(grey), Float(peak)]
        }
    }

    /// The kernel, compiled once per process on first use; a failure is logged once and the curve
    /// then leaves pictures as they are.
    static let kernel: Result<CIColorKernel, any Error> = {
        let start = ContinuousClock.now
        do {
            guard let kernel = try CIKernel.kernels(withMetalString: source).first as? CIColorKernel else {
                throw LuminanceCurveError.kernelMissing
            }
            OtosLog.rendering.noticeOperation("luminanceCurve.kernel", phase: "compiled", fields: [
                "ms": "\(DiagnosticsTiming.milliseconds(since: start))",
            ])
            return .success(kernel)
        } catch {
            OtosLog.rendering.errorOperation("luminanceCurve.kernel", phase: "failed", fields: ["error": String(describing: error)])
            return .failure(error)
        }
    }()

    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    [[stitchable]] float4 otosLuminanceCurve(coreimage::sample_t s, float gain, float gainShoulder, float slope,
                                             float slopeBend, float whiteStops, float grey, float peak) {
        float3 rgb = s.rgb;
        float y = dot(float3(0.2126f, 0.7152f, 0.0722f), rgb);
        if (y <= 1e-9f) return s;
        float x = log2(y / grey) + gain;
        if (x > 0.0f && gain > 0.0f) x /= 1.0f + x * gainShoulder;
        float out;
        if (x <= 0.0f) {
            out = slope * x;
        } else {
            float sx = slope * min(x, whiteStops);
            out = sx / (1.0f + sx * slopeBend);
            if (x > whiteStops) {
                float d = 1.0f + slope * whiteStops * slopeBend;
                out += (x - whiteStops) * slope / (d * d);
            }
        }
        float yt = grey * exp2(out);
        rgb *= yt / y;
        // A colour whose brightest channel passes the peak moves toward its luminance until it fits.
        float mx = max(rgb.r, max(rgb.g, rgb.b));
        if (mx > peak && yt < peak) {
            rgb = yt + (rgb - yt) * clamp((peak - yt) / (mx - yt), 0.0f, 1.0f);
        }
        return float4(rgb, s.a);
    }
    """
}

nonisolated enum LuminanceCurveError: Error, Equatable {
    case kernelMissing
}
