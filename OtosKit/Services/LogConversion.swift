import CoreImage
import Foundation
import MediaMetadata
import OSLog
import simd

/// Log conversion guide
///
/// The one owner of how a camera log clip becomes HLG (ADR 0066). A log clip's pixels hold
/// the maker's log curve, which no Apple framework decodes (Core Media's transfer functions
/// stop at 709, 2020, HLG, PQ, linear and sRGB), so without this the clip plays flat and
/// grey. Every surface that shows or exports a converted frame calls ``hlg(from:fullRange:)``.
///
/// The conversion is ITU-R BT.2408's scene-light route, with each maker's published curve
/// and gamut and nothing of Otos's own:
/// 1. the stored code value, from the decoded R′G′B′ and the file's range (`codeScale`);
/// 2. the maker's inverse curve, to scene-linear reflectance (0.18 = an 18% grey card);
/// 3. the maker's gamut to BT.2020, by normalised primary matrices from published primaries;
/// 4. the BT.2408 gain that puts 100% reflectance at HDR Reference White (75% HLG);
/// 5. the BT.2100 HLG OETF, clipped to [0, 1] (no OOTF: HLG keeps it in the display).
///
/// Steps 1, 2 and 5 run per pixel in one Metal Core Image kernel, compiled from source the
/// first time a conversion runs in the process; step 3 and 4 are one 3×3 matrix computed
/// here and handed to it. A kernel, not a `CIColorCube`: a cube stores 8-bit cells and clamps
/// to [0, 1] (measured on macOS 27, research 2026-11-29), which bands 10-bit HDR. Compiled
/// from source because a build-time metallib needs Xcode's separately installed Metal
/// toolchain.
nonisolated struct LogConversion: Equatable, Sendable {
    let curve: LogCurve
    let gamut: LogGamut

    /// The conversion for `encoding`; a file that names only the curve gets the maker's
    /// default gamut for it.
    init(_ encoding: LogEncoding) {
        curve = encoding.curve
        gamut = encoding.gamut ?? encoding.curve.defaultGamut
    }

    init(curve: LogCurve, gamut: LogGamut) {
        self.curve = curve
        self.gamut = gamut
    }

    /// The conversion a video's frames go through: the person's choice when there is one
    /// (`EditRecipe.logEncoding`), else what its file records; nil for a clip shown as
    /// recorded.
    init?(recorded: LogEncoding?, choice: LogEncodingChoice?) {
        switch choice {
        case .asRecorded?:
            return nil
        case let .encoding(chosen)?:
            self.init(chosen)
        case nil:
            guard let recorded else {
                return nil
            }
            self.init(recorded)
        }
    }

    /// The frame as HLG. `frame` is the decoded frame as Core Image makes it from the pixel
    /// buffer — tagged with whatever colour space the file's tags imply (sRGB when, as for
    /// every log clip, they name no transfer function), or, made with a `nil` colour space,
    /// the bare R′G′B′ — and the result is in the working space, tagged BT.2100 HLG, for
    /// adjustments and output to act on. `fullRange` is the file's
    /// `FullRangeVideo`: a maker that defines its curve on stored code values needs it to
    /// recover them from R′G′B′.
    func hlg(from frame: CIImage, fullRange: Bool) throws -> CIImage {
        let kernel = try Self.kernel.get()
        let encoded = frame.colorSpace.flatMap { frame.matchedFromWorkingSpace(to: $0) } ?? frame
        let matrix = Self.sceneToHLGScene(gamut)
        let scale = codeScale(fullRange: fullRange)
        guard let converted = kernel.apply(
            extent: encoded.extent,
            arguments: [
                encoded,
                Float(curve.kernelIndex),
                Float(scale.multiplier),
                Float(scale.offset),
                CIVector(x: matrix[0][0], y: matrix[1][0], z: matrix[2][0]),
                CIVector(x: matrix[0][1], y: matrix[1][1], z: matrix[2][1]),
                CIVector(x: matrix[0][2], y: matrix[1][2], z: matrix[2][2]),
            ]
        ), let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        else {
            throw LogConversionError.kernelDidNotApply
        }
        return converted.matchedToWorkingSpace(from: hlg) ?? converted
    }

    /// How a decoded R′G′B′ value becomes the value the maker's curve is written in:
    /// `value = R′ × multiplier + offset`.
    ///
    /// Sony, Canon, Panasonic, Fujifilm, Nikon and DJI write their curves on the stored
    /// 10-bit code value over 1023 (their 18% grey "IRE" figures are that code on a
    /// legal-range waveform). A full-range file stores R′ × 1023, so R′ is the value; a
    /// video-range file stores 64 + 876 R′. Apple writes its curve on the normalised signal
    /// itself (its white paper's table is "10 bit, full range"), which is R′ in either range.
    func codeScale(fullRange: Bool) -> (multiplier: Double, offset: Double) {
        if curve == .appleLog || fullRange {
            return (1, 0)
        }
        return (876.0 / 1023.0, 64.0 / 1023.0)
    }
}

nonisolated enum LogConversionError: Error, Equatable {
    case kernelDidNotApply
}

// MARK: - Gamut and scene-light gain

nonisolated extension LogConversion {
    /// BT.2408's scene-light gain: the scene-linear BT.2020 value of 100% reflectance, HDR
    /// Reference White, which is 75% HLG — the HLG OETF's inverse at 0.75 (BT.2408-9 §2.1,
    /// Table 1). 18% grey then lands at 37.8% HLG, Table 1's 38%.
    static let referenceWhiteGain: Double = HLG.inverseOETF(0.75)

    /// The matrix that takes scene-linear `gamut` RGB to the HLG scene signal E in BT.2020:
    /// BT.2020's inverse primary matrix times `gamut`'s primary matrix, times the gain.
    /// Columns-major `simd_double3x3`; row `r` of the product is `matrix[0][r]`, `[1][r]`,
    /// `[2][r]`.
    static func sceneToHLGScene(_ gamut: LogGamut) -> simd_double3x3 {
        referenceWhiteGain * (Primaries.rec2020.rgbToXYZ.inverse * gamut.primaries.rgbToXYZ)
    }
}

/// A set of RGB primaries and a white point in CIE 1931 xy, and the normalised primary matrix
/// (SMPTE RP 177) they define.
nonisolated struct Primaries: Equatable, Sendable {
    let red: SIMD2<Double>
    let green: SIMD2<Double>
    let blue: SIMD2<Double>
    let white: SIMD2<Double>

    /// D65 as every maker here and BT.2100 state it.
    static let d65 = SIMD2(0.3127, 0.3290)

    static let rec709 = Primaries(red: [0.640, 0.330], green: [0.300, 0.600], blue: [0.150, 0.060], white: d65)
    static let rec2020 = Primaries(red: [0.708, 0.292], green: [0.170, 0.797], blue: [0.131, 0.046], white: d65)

    /// RGB → XYZ, white normalised to Y = 1.
    var rgbToXYZ: simd_double3x3 {
        func xyz(_ xy: SIMD2<Double>) -> SIMD3<Double> {
            SIMD3(xy.x / xy.y, 1, (1 - xy.x - xy.y) / xy.y)
        }
        let primaries = simd_double3x3(columns: (xyz(red), xyz(green), xyz(blue)))
        let scale = primaries.inverse * xyz(white)
        return simd_double3x3(columns: (
            primaries.columns.0 * scale.x,
            primaries.columns.1 * scale.y,
            primaries.columns.2 * scale.z
        ))
    }
}

nonisolated extension LogGamut {
    /// The maker's published primaries (research 2026-11-29 names each document). All are D65.
    var primaries: Primaries {
        switch self {
        case .sGamut, .sGamut3:
            Primaries(red: [0.730, 0.280], green: [0.140, 0.855], blue: [0.100, -0.050], white: Primaries.d65)
        case .sGamut3Cine:
            Primaries(red: [0.766, 0.275], green: [0.225, 0.800], blue: [0.089, -0.087], white: Primaries.d65)
        case .cinemaGamut:
            Primaries(red: [0.740, 0.270], green: [0.170, 1.140], blue: [0.080, -0.100], white: Primaries.d65)
        case .rec709:
            .rec709
        case .rec2020, .fGamut:
            .rec2020
        case .vGamut:
            Primaries(red: [0.730, 0.280], green: [0.165, 0.840], blue: [0.100, -0.030], white: Primaries.d65)
        case .fGamutC:
            Primaries(red: [0.7347, 0.2653], green: [0.0263, 0.9737], blue: [0.1173, -0.0224], white: Primaries.d65)
        case .dGamut:
            Primaries(red: [0.71, 0.31], green: [0.21, 0.88], blue: [0.09, -0.08], white: Primaries.d65)
        case .appleWideGamut:
            Primaries(red: [0.725, 0.301], green: [0.221, 0.814], blue: [0.068, -0.076], white: Primaries.d65)
        }
    }
}

nonisolated extension LogCurve {
    /// The gamut a camera pairs with this curve when the file names only the curve: the
    /// maker's own pairing, or the default of the picture profile that carries the curve.
    var defaultGamut: LogGamut {
        switch self {
        case .sLog2: .sGamut
        case .sLog3: .sGamut3Cine
        case .canonLog, .canonLog2, .canonLog3: .cinemaGamut
        case .vLog: .vGamut
        case .fLog, .fLog2: .fGamut
        case .nLog: .rec2020
        case .dLog: .dGamut
        case .appleLog: .rec2020
        }
    }

    /// The curve's case in the kernel's switch. Stable numbers, not the declaration order.
    var kernelIndex: Int {
        switch self {
        case .sLog2: 1
        case .sLog3: 2
        case .canonLog: 3
        case .canonLog2: 4
        case .canonLog3: 5
        case .vLog: 6
        case .fLog: 7
        case .fLog2: 8
        case .nLog: 9
        case .dLog: 10
        case .appleLog: 11
        }
    }
}

// MARK: - HLG

/// ITU-R BT.2100-3 Table 5, the HLG OETF, and its inverse.
nonisolated enum HLG {
    static let a = 0.17883277
    static let b = 1 - 4 * a
    static let c = 0.5 - a * log(4 * a)

    static func oetf(_ e: Double) -> Double {
        e <= 1.0 / 12.0 ? (3 * max(e, 0)).squareRoot() : a * log(12 * e - b) + c
    }

    static func inverseOETF(_ signal: Double) -> Double {
        signal <= 0.5 ? signal * signal / 3 : (exp((signal - c) / a) + b) / 12
    }
}

// MARK: - Kernel

nonisolated extension LogConversion {
    /// The kernel, compiled once per process on first use (about 1.3 s cold, 80 ms with the
    /// system's shader cache warm, measured on macOS 27). A failure is kept, logged once and
    /// thrown to every caller: the source is fixed, so it does not heal by trying again.
    static let kernel: Result<CIColorKernel, any Error> = {
        let start = ContinuousClock.now
        do {
            let kernels = try CIKernel.kernels(withMetalString: kernelSource)
            guard let kernel = kernels.first(where: { $0.name == "otosLogToHLG" }) as? CIColorKernel else {
                throw LogConversionError.kernelDidNotApply
            }
            let elapsed = DiagnosticsTiming.milliseconds(since: start)
            OtosLog.rendering.notice("op=logConversion.kernel outcome=compiled ms=\(elapsed, privacy: .public)")
            return .success(kernel)
        } catch {
            OtosLog.rendering.error("op=logConversion.kernel outcome=failed error=\(String(describing: error), privacy: .public)")
            return .failure(error)
        }
    }()

    /// Every maker's inverse curve, as published (research 2026-11-29 quotes each), from the
    /// curve's value `v` to scene-linear reflectance; then the gamut matrix and the HLG OETF.
    static let kernelSource = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    static float decodeLog(float v, int curve) {
        switch (curve) {
        case 1: { // Sony S-Log2: legal to full, S-Log, reflection ×0.9, then ×219/155
            float x = (v * 1023.0f - 64.0f) / 876.0f;
            float r = x >= 0.030001222851889303f
                ? pow(10.0f, (x - 0.616596f - 0.03f) / 0.432699f) - 0.037584f
                : (x - 0.030001222851889303f) / 5.0f;
            return r * 0.9f * 219.0f / 155.0f;
        }
        case 2: // Sony S-Log3
            return v >= 171.2102946929f / 1023.0f
                ? pow(10.0f, (v * 1023.0f - 420.0f) / 261.5f) * (0.18f + 0.01f) - 0.01f
                : (v * 1023.0f - 95.0f) * 0.01125f / (171.2102946929f - 95.0f);
        case 3: { // Canon Log
            float x = (v * 1023.0f - 64.0f) / 876.0f;
            float r = x < 0.0730597f
                ? -(pow(10.0f, (0.0730597f - x) / 0.529136f) - 1.0f) / 10.1596f
                : (pow(10.0f, (x - 0.0730597f) / 0.529136f) - 1.0f) / 10.1596f;
            return r * 0.9f;
        }
        case 4: { // Canon Log 2
            float x = (v * 1023.0f - 64.0f) / 876.0f;
            float r = x < 0.035388128f
                ? -(pow(10.0f, (0.035388128f - x) / 0.281863093f) - 1.0f) / 87.09937546f
                : (pow(10.0f, (x - 0.035388128f) / 0.281863093f) - 1.0f) / 87.09937546f;
            return r * 0.9f;
        }
        case 5: { // Canon Log 3
            float x = (v * 1023.0f - 64.0f) / 876.0f;
            float r;
            if (x < 0.04076162f) {
                r = -(pow(10.0f, (0.07623209f - x) / 0.42889912f) - 1.0f) / 14.98325f;
            } else if (x <= 0.105357102f) {
                r = (x - 0.073059361f) / 2.3069815f;
            } else {
                r = (pow(10.0f, (x - 0.069886632f) / 0.42889912f) - 1.0f) / 14.98325f;
            }
            return r * 0.9f;
        }
        case 6: // Panasonic V-Log
            return v < 0.181f ? (v - 0.125f) / 5.6f : pow(10.0f, (v - 0.598206f) / 0.241514f) - 0.00873f;
        case 7: // Fujifilm F-Log
            return v >= 0.100537775223865f
                ? pow(10.0f, (v - 0.790453f) / 0.344676f) / 0.555556f - 0.009468f / 0.555556f
                : (v - 0.092864f) / 8.735631f;
        case 8: // Fujifilm F-Log2
            return v >= 0.100686685370811f
                ? pow(10.0f, (v - 0.384316f) / 0.245281f) / 5.555556f - 0.064829f / 5.555556f
                : (v - 0.092864f) / 8.799461f;
        case 9: { // Nikon N-Log, on 10-bit code values
            float x = v * 1023.0f;
            return x < 452.0f ? pow(x / 650.0f, 3.0f) - 0.0075f : exp((x - 619.0f) / 150.0f);
        }
        case 10: // DJI D-Log
            return v <= 0.14f
                ? (v - 0.0929f) / 6.025f
                : (pow(10.0f, 3.89616f * v - 2.27752f) - 0.0108f) / 0.9892f;
        case 11: { // Apple Log
            const float r0 = -0.05641088f;
            const float c = 47.28711236f;
            const float beta = 0.00964052f;
            const float gamma = 0.08550479f;
            const float delta = 0.69336945f;
            const float pt = c * (0.01f - r0) * (0.01f - r0);
            if (v >= pt) { return pow(2.0f, (v - delta) / gamma) - beta; }
            if (v >= 0.0f) { return sqrt(v / c) + r0; }
            return r0;
        }
        default:
            return v;
        }
    }

    static float hlgOETF(float e) {
        const float a = 0.17883277f;
        const float b = 1.0f - 4.0f * a;
        const float c = 0.5f - a * log(4.0f * a);
        e = clamp(e, 0.0f, 1.0f);
        return e <= 1.0f / 12.0f ? sqrt(3.0f * e) : a * log(12.0f * e - b) + c;
    }

    [[stitchable]] float4 otosLogToHLG(coreimage::sample_t s, float curve, float multiplier, float offset,
                                       float3 row0, float3 row1, float3 row2) {
        int index = int(curve + 0.5f);
        float3 v = s.rgb * multiplier + offset;
        float3 scene = float3(decodeLog(v.r, index), decodeLog(v.g, index), decodeLog(v.b, index));
        float3 e = float3(dot(row0, scene), dot(row1, scene), dot(row2, scene));
        return float4(hlgOETF(e.r), hlgOETF(e.g), hlgOETF(e.b), s.a);
    }
    """
}
