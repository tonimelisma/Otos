import CoreImage
import Foundation
import OSLog

/// Camera Auto target guide (issue #37, ADR 0076)
///
/// The camera look the owner judged in rounds 1–5, which camera Auto's slider fit aims at
/// (`CameraAuto.fit`) and nothing renders under the sliders: the tone and colour half of the
/// look for a camera's neutral HLG (`docs/research/2026-11-30-default-look-for-camera-hlg.md`,
/// "Specification", S1 and S3):
/// a tone curve on luminance alone, with mid slope 1.3 about grey, a soft-clip shoulder that ends
/// exactly at the camera's white on the display peak, and a toe; chroma in Oklab with the
/// iPhone-measured envelope and vibrance that spares skin; gamut compression; and the HLG encode.
///
/// The working space is scene-linear BT.2020 scaled so HLG 38 % is grey, 0.18, and the camera's
/// white, HLG 100 %, is `white` = 3.74: `rgb = 3.74 · HLG⁻¹(R′G′B′)`. Two Core Image kernels
/// move a frame into and out of it — `scene(from:)` and `look(gain:to:)` — and the local contrast
/// stage (`LocalContrast`, ADR 0072) acts between them, on scene light, before the exposure gain.
/// Both are Metal kernels compiled from source on first use, as `LogConversion`'s.
nonisolated enum CameraAutoTarget {
    /// The camera's white, HLG 100 %, in the working space.
    static let white = 3.74
    /// Scene grey, HLG 38 %.
    static let grey = 0.18
    /// The tone curve's slope at grey.
    static let slope = 1.3
    /// The toe's strength.
    static let toe = 0.002
    /// BT.2020 luminance.
    static let luma = SIMD3<Double>(0.2627, 0.6780, 0.0593)

    /// The display's luminance for a working-space luminance `y`, cd/m², on a 1000 cd/m² HLG display
    /// (BT.2100's OOTF, system gamma 1.2).
    static func nits(_ y: Double) -> Double {
        1000 * pow(max(y, 0) / white, 1.2)
    }

    /// The frame as working-space scene light: `frame` is in Core Image's working space (any
    /// colour space it came from, HLG for a camera's clip), and the result holds 3.74 · HLG⁻¹ of
    /// its BT.2100 HLG signal, untagged, for the local contrast analysis and the look to read.
    static func scene(from frame: CIImage) throws -> CIImage {
        let kernels = try Self.kernels.get()
        let signal = frame.matchedFromWorkingSpace(to: hlgSpace) ?? frame
        guard let scene = kernels.scene.apply(extent: signal.extent, arguments: [signal]) else {
            throw CameraAutoTargetError.kernelDidNotApply
        }
        return scene
    }

    /// The look at exposure gain `gain` applied to working-space scene light, back in Core Image's
    /// working space from BT.2100 HLG.
    static func look(gain: Double, to scene: CIImage) throws -> CIImage {
        let kernels = try Self.kernels.get()
        let curve = CameraCurve(gain: gain)
        guard let signal = kernels.look.apply(extent: scene.extent, arguments: [scene] + curve.kernelArguments) else {
            throw CameraAutoTargetError.kernelDidNotApply
        }
        return signal.matchedToWorkingSpace(from: hlgSpace) ?? signal
    }

    static let hlgSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? CGColorSpaceCreateDeviceRGB()

    struct Kernels: Sendable {
        let scene: CIColorKernel
        let look: CIColorKernel
    }

    /// The kernels, compiled once per process on first use. A failure is kept, logged once and
    /// thrown to every caller: the source is fixed, so it does not heal by trying again.
    static let kernels: Result<Kernels, any Error> = {
        let start = ContinuousClock.now
        do {
            guard let scene = try CIKernel.kernels(withMetalString: sceneSource).first as? CIColorKernel,
                  let look = try CIKernel.kernels(withMetalString: lookSource).first as? CIColorKernel
            else {
                throw CameraAutoTargetError.kernelDidNotApply
            }
            OtosLog.rendering.noticeOperation("cameraLook.kernel", phase: "compiled", fields: [
                "ms": "\(DiagnosticsTiming.milliseconds(since: start))",
            ])
            return .success(Kernels(scene: scene, look: look))
        } catch {
            OtosLog.rendering.errorOperation("cameraLook.kernel", phase: "failed", fields: ["error": String(describing: error)])
            return .failure(error)
        }
    }()

    /// The helpers both kernels share: the curve, BT.2020 luminance and HLG's two halves.
    static let helperSource = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    \(CameraCurve.metalSource)

    constant float3 Y2020 = float3(0.2627f, 0.6780f, 0.0593f);

    static float hlgInverse(float e) {
        const float a = 0.17883277f;
        const float b = 1.0f - 4.0f * a;
        const float c = 0.5f - a * log(4.0f * a);
        float m = fabs(e);
        float v = m <= 0.5f ? m * m / 3.0f : (exp((m - c) / a) + b) / 12.0f;
        return e < 0.0f ? -v : v;
    }

    static float hlgEncode(float e) {
        const float a = 0.17883277f;
        const float b = 1.0f - 4.0f * a;
        const float c = 0.5f - a * log(4.0f * a);
        e = max(e, 0.0f);
        return clamp(e <= 1.0f / 12.0f ? sqrt(3.0f * e) : a * log(12.0f * e - b) + c, 0.0f, 1.0f);
    }
    """

    /// S1, per pixel. Each kernel is compiled from a source of its own: Core Image takes two
    /// kernels compiled from one source for one another when it caches a render
    /// (`docs/lessons.md`), and drew one kernel's output for the other's.
    static let sceneSource = helperSource + """
    [[stitchable]] float4 otosCameraScene(coreimage::sample_t s) {
        return float4(3.74f * hlgInverse(s.r), 3.74f * hlgInverse(s.g), 3.74f * hlgInverse(s.b), s.a);
    }
    """

    /// S3, per pixel.
    static let lookSource = helperSource + """
    static float signedCbrt(float v) { return v < 0.0f ? -pow(-v, 1.0f / 3.0f) : pow(v, 1.0f / 3.0f); }

    static float3 toOklab(float3 rgb) {
        // BT.2020 → XYZ (D65) → Oklab's LMS, as one matrix; then Oklab's M2.
        float3 lms = float3(dot(float3(0.6166883255f, 0.3601590840f, 0.0230434239f), rgb),
                            dot(float3(0.2651399976f, 0.6358564325f, 0.0990304958f), rgb),
                            dot(float3(0.1001505867f, 0.2040045037f, 0.6963247170f), rgb));
        lms = float3(signedCbrt(lms.x), signedCbrt(lms.y), signedCbrt(lms.z));
        return float3(dot(float3(0.2104542553f, 0.7936177850f, -0.0040720468f), lms),
                      dot(float3(1.9779984951f, -2.4285922050f, 0.4505937099f), lms),
                      dot(float3(0.0259040371f, 0.7827717662f, -0.8086757660f), lms));
    }

    static float3 fromOklab(float3 lab) {
        float3 lms = float3(dot(float3(1.0f, 0.3963377922f, 0.2158037581f), lab),
                            dot(float3(1.0f, -0.1055613423f, -0.0638541748f), lab),
                            dot(float3(1.0f, -0.0894841821f, -1.2914855379f), lab));
        lms = lms * lms * lms;
        return float3(dot(float3(2.1401405251f, -1.2463562245f, 0.1064318237f), lms),
                      dot(float3(-0.8848319217f, 2.1631729127f, -0.2783622701f), lms),
                      dot(float3(-0.0485788187f, -0.4544915636f, 1.5023564748f), lms));
    }

    // The iPhone's chroma by rendered luminance, relative to 50–100 cd/m², linear in log10 L.
    static float envelope(float nits) {
        const float L[11] = {0.25f, 1.0f, 3.16f, 7.07f, 14.1f, 31.6f, 70.7f, 141.0f, 283.0f, 529.0f, 837.0f};
        const float K[11] = {0.72f, 0.85f, 0.83f, 0.91f, 0.96f, 1.0f, 1.0f, 0.91f, 0.76f, 0.46f, 0.21f};
        float x = log10(max(nits, 1e-6f));
        if (x <= log10(L[0])) return K[0];
        for (int i = 1; i < 11; i++) {
            float x1 = log10(L[i]);
            if (x <= x1) {
                float x0 = log10(L[i - 1]);
                return mix(K[i - 1], K[i], (x - x0) / (x1 - x0));
            }
        }
        return K[10];
    }

    static float gamutChannel(float c, float ach) {
        const float thr = 0.80f, lim = 1.20f, p = 1.2f;
        const float scl = 0.3219827938f;
        float d = (ach - c) / ach;
        if (d > thr) {
            float n = max((d - thr) / scl, 0.0f);
            d = thr + scl * n / pow(1.0f + pow(n, p), 1.0f / p);
        }
        return max(ach - d * ach, 0.0f);
    }

    [[stitchable]] float4 otosCameraLook(coreimage::sample_t s, float gain, float xe, float invUp, float g0) {
        float3 rgb = s.rgb;
        float y = dot(Y2020, rgb);
        float yt = otosCameraCurve(max(y, 0.0f), gain, xe, invUp, g0);
        rgb = y > 1e-9f ? rgb * (yt / y) : float3(0.0f);

        // Chroma: lightness and hue held in Oklab.
        float3 lab = toOklab(rgb);
        float chroma = length(lab.yz);
        float hue = atan2(lab.z, lab.y) * 57.29577951f;
        float sat = lab.x > 1e-6f ? chroma / lab.x : 0.0f;
        float xOut = log2(max(yt, 1e-12f) / 0.18f);
        float nits = 1000.0f * pow(max(yt, 0.0f) / 3.74f, 1.2f);
        float wMid = smoothstep(-5.0f, -2.0f, xOut) * (1.0f - smoothstep(1.5f, 3.5f, xOut));
        float wLow = clamp(1.0f - sat / 0.30f, 0.0f, 1.0f);
        float dh = fmod(hue - 46.0f + 180.0f + 720.0f, 360.0f) - 180.0f;
        float wSkin = exp(-0.5f * (dh / 15.0f) * (dh / 15.0f));
        float k = envelope(nits) * (1.0f + 0.30f * wMid * wLow * (1.0f - 0.70f * wSkin));
        lab.yz *= k;
        rgb = fromOklab(lab);
        float y2 = dot(Y2020, rgb);
        if (y2 > 1e-9f) rgb *= yt / y2;

        // Gamut compression toward the brightest channel.
        float ach = max(rgb.r, max(rgb.g, rgb.b));
        if (ach > 1e-9f) {
            rgb = float3(gamutChannel(rgb.r, ach), gamutChannel(rgb.g, ach), gamutChannel(rgb.b, ach));
        }
        // Above the peak: toward luminance until the brightest channel fits.
        float y3 = dot(Y2020, rgb);
        float mx = max(rgb.r, max(rgb.g, rgb.b));
        if (mx > 3.74f) {
            rgb = y3 + (rgb - y3) * clamp((3.74f - y3) / (mx - y3), 0.0f, 1.0f);
        }
        rgb /= 3.74f;
        return float4(hlgEncode(rgb.r), hlgEncode(rgb.g), hlgEncode(rgb.b), s.a);
    }
    """
}

nonisolated enum CameraAutoTargetError: Error, Equatable {
    case kernelDidNotApply
}

/// The look's tone curve at exposure gain `gain` (S3): grey at gain 1 stays 0.18, the camera's
/// white lands exactly on the peak, 3.74, for every gain. One definition for the planner, which
/// evaluates it on the CPU (`callAsFunction`), and the kernels (`metalSource`, from
/// `kernelArguments`), so a plan's statistics are those of the rendered frames.
nonisolated struct CameraCurve: Equatable, Sendable {
    let gain: Double
    /// log2 of the camera's white after the gain, in stops over grey.
    let whiteStops: Double
    /// 1 / U′, the soft clip's scale; 0 when the white needs no shoulder (U′ = ∞).
    let inverseShoulder: Double
    /// The toe's preimage of grey.
    let toeGrey: Double

    static func inverseToe(_ v: Double) -> Double {
        (v + (v * v + 4 * v * CameraAutoTarget.toe).squareRoot()) / 2
    }

    init(gain: Double) {
        self.gain = gain
        toeGrey = Self.inverseToe(CameraAutoTarget.grey)
        let headroom = log2(Self.inverseToe(CameraAutoTarget.white) / toeGrey)
        whiteStops = log2(gain * CameraAutoTarget.white / CameraAutoTarget.grey)
        let shoulderStart = CameraAutoTarget.slope * whiteStops
        inverseShoulder = shoulderStart > headroom ? (shoulderStart / headroom - 1) / shoulderStart : 0
    }

    /// The curve's output for working-space luminance `y` before the gain.
    func callAsFunction(_ y: Double) -> Double {
        guard y > 0 else { return 0 }
        let x = log2(max(gain * y, 1e-12) / CameraAutoTarget.grey)
        let sx = CameraAutoTarget.slope * min(x, whiteStops)
        let u = sx <= 0 ? sx : sx / (1 + sx * inverseShoulder)
        let v = toeGrey * pow(2, u)
        return v * v / (v + CameraAutoTarget.toe)
    }

    /// The kernels' arguments after the image: gain, white stops, 1 / U′, the toe's grey.
    var kernelValues: [Float] {
        [Float(gain), Float(whiteStops), Float(inverseShoulder), Float(toeGrey)]
    }

    var kernelArguments: [Any] {
        kernelValues
    }

    /// The curve in Metal, for every kernel that evaluates it (the look, and the local contrast
    /// stage's black guard).
    static let metalSource = """
    static float otosCameraCurve(float y, float gain, float xe, float invUp, float g0) {
        if (y <= 0.0f) return 0.0f;
        float x = log2(max(gain * y, 1e-12f) / 0.18f);
        float sx = 1.3f * min(x, xe);
        float u = sx <= 0.0f ? sx : sx / (1.0f + sx * invUp);
        float v = g0 * exp2(u);
        return v * v / (v + 0.002f);
    }
    """
}

nonisolated struct CameraAutoPlan: Codable, Equatable, Hashable, Sendable {
    /// The exposure rule the plan was made with.
    var rule: CameraExposure.Rule
    /// The exposure gain G, linear, applied after local contrast and inside the look's curve.
    var gain: Double
    /// The darkening half's strength (β_hi) and the lifting half's (β_lo): 1 is no change.
    var betaDarken: Double
    var betaLift: Double
    /// The lifting half's scale S, −1…1, and the darkening half's H, 0 or 1.
    var shadows: Double
    var highlights: Double

    /// The local contrast stage's setting for this plan (S4).
    var localContrast: LocalContrast.Setting {
        CameraAutoTarget.localContrast(
            gain: gain, betaDarken: betaDarken, betaLift: betaLift, shadows: shadows, highlights: highlights
        )
    }

    /// The plan in an `op=` log line.
    var logValue: String {
        String(
            format: "%@ G=%.3f(%+.2fstops) bHi=%.4f bLo=%.4f S=%.4f H=%.0f",
            rule.rawValue, gain, log2(gain), betaDarken, betaLift, shadows, highlights
        )
    }
}

nonisolated extension CameraAutoTarget {
    /// The local contrast stage's log domain: 12 stops under grey to 6 over, in scene stops.
    static let logMin = Float(log2(CameraAutoTarget.grey) - 12)
    static let logRange: Float = 18
    /// K: 16 intensity levels.
    static let intensityLevels = 16
    /// σ: one display stop through slope 1.3 and system gamma 1.2.
    static let sigma: Float = 1 / 1.56
    /// The guided regression's ε, 1.3·10⁻³ · 14² / 1.56² scene stops², in the 0…1 domain.
    static let epsilon = Float(1.3e-3 * 14 * 14 / (1.56 * 1.56) / (18 * 18))
    /// BT.2408 reference white and the level the round's "near the peak" share counts from,
    /// cd/m² on a 1000 cd/m² display.
    static let referenceWhiteNits = 203.0
    static let nearPeakNits = 800.0
    /// The black guard, in stops of display luminance under the 1000 cd/m² peak.
    static let blackGuard: ClosedRange<Float> = -13 ... -10

    static func localContrast(
        gain: Double, betaDarken: Double, betaLift: Double, shadows: Double, highlights: Double
    ) -> LocalContrast.Setting {
        LocalContrast.Setting(
            logMin: logMin, logRange: logRange, logPeak: Float(log2(CameraAutoTarget.white)),
            levels: intensityLevels, sigma: sigma, betaLift: Float(betaLift), betaDarken: Float(betaDarken),
            shadows: Float(shadows), highlights: Float(highlights),
            luma: SIMD3(Float(CameraAutoTarget.luma.x), Float(CameraAutoTarget.luma.y), Float(CameraAutoTarget.luma.z)),
            blackGuard: .cameraCurve(CameraCurve(gain: gain), blackGuard),
            epsilon: epsilon
        )
    }

    /// `frame`, in the working space as Core Image decodes a camera's HLG (or a log clip's
    /// conversion), drawn with `plan` through the look (S1, S4, S3), back in the working space:
    /// the picture camera Auto's sliders are fitted to. A frame keeps its extent.
    static func applied(_ plan: CameraAutoPlan, to frame: CIImage) throws -> CIImage {
        let scene = try CameraAutoTarget.scene(from: frame)
        let contrasted = LocalContrast.applied(plan.localContrast, to: scene)
        return try CameraAutoTarget.look(gain: plan.gain, to: contrasted)
    }
}
