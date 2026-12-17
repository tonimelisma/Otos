import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import OSLog

/// Draws the Curve, Color Mixer and Calibration sections of a recipe (`ColorGrade.swift`,
/// ADR 0088). Values are Core Image's linear working space, extended sRGB with 1.0 at reference
/// white; nothing is clipped, so a curve whose white is above 100% puts light above white, which
/// a picture's gain map keeps (ADR 0087). A neutral value draws nothing.
///
/// - **Calibration** mixes red, green and blue light (`CIColorMatrix`).
/// - **Curve** bends red, green and blue each along one smooth curve through ten tones as the eye
///   spaces them, and straight on past black and white.
/// - **Color Mixer** first sets how far every color is from gray, on those same tones, then turns
///   and scales each hue in CIELAB. Between two colors the two share, and a nearly gray color
///   is moved less than a strong one.
nonisolated enum ColorGradeFilters {
    static func calibrated(_ image: CIImage, by calibration: ColorCalibration) -> CIImage {
        guard calibration != .neutral else { return image }
        let rows = calibration.rows
        func vector(_ row: SIMD3<Double>) -> CIVector {
            CIVector(x: row.x, y: row.y, z: row.z, w: 0)
        }
        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = image
        matrix.rVector = vector(rows.red)
        matrix.gVector = vector(rows.green)
        matrix.bVector = vector(rows.blue)
        return matrix.outputImage ?? image
    }

    static func curved(_ image: CIImage, by curve: ToneCurve) -> CIImage {
        guard curve != .neutral, case let .success(kernels) = kernels else { return image }
        let y = ToneCurve.Point.allCases.map { CGFloat(curve.output($0)) }
        return kernels.curve.apply(extent: image.extent, arguments: [
            image, CIVector(x: y[0], y: y[1], z: y[2], w: y[3]), CIVector(x: y[4], y: y[5], z: y[6], w: y[7]), CIVector(x: y[8], y: y[9]),
        ]) ?? image
    }

    static func mixed(_ image: CIImage, by mixer: ColorMixer) -> CIImage {
        guard mixer != .neutral, case let .success(kernels) = kernels else { return image }
        func vectors(_ property: ColorMixer.Property) -> [CIVector] {
            let v = mixer.all(property).map { CGFloat($0 / 100) }
            return [CIVector(x: v[0], y: v[1], z: v[2], w: v[3]), CIVector(x: v[4], y: v[5], z: v[6], w: v[7])]
        }
        return kernels.mixer.apply(
            extent: image.extent,
            arguments: [image, CIVector(x: mixer[.saturation] / 100, y: mixer[.vibrance] / 100)]
                + vectors(.hue) + vectors(.saturation) + vectors(.luminance)
        ) ?? image
    }

    /// The light of a tone as the eye spaces them, 0…1 and past it.
    static func linear(_ tone: Double) -> Double {
        tone <= 0.04045 ? tone / 12.92 : pow((tone + 0.055) / 1.055, 2.4)
    }

    struct Kernels {
        let curve: CIColorKernel
        let mixer: CIColorKernel
    }

    /// Compiled once per process on first use; a failure is logged once, and the sections then
    /// draw nothing.
    static let kernels: Result<Kernels, any Error> = {
        let start = ContinuousClock.now
        do {
            let compiled = try CIKernel.kernels(withMetalString: source)
            func kernel(_ name: String) throws -> CIColorKernel {
                guard let kernel = compiled.first(where: { $0.name == name }) as? CIColorKernel else {
                    throw ColorGradeError.kernelMissing(name)
                }
                return kernel
            }
            let kernels = try Kernels(curve: kernel("otosToneCurve"), mixer: kernel("otosColorMixer"))
            OtosLog.rendering.noticeOperation("colorGrade.kernel", phase: "compiled", fields: [
                "ms": "\(DiagnosticsTiming.milliseconds(since: start))",
            ])
            return .success(kernels)
        } catch {
            OtosLog.rendering.errorOperation("colorGrade.kernel", phase: "failed", fields: ["error": String(describing: error)])
            return .failure(error)
        }
    }()

    private static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    // The sRGB tone curve, mirrored under black.
    static float3 encoded(float3 v) {
        float3 a = abs(v);
        return sign(v) * select(1.055f * pow(a, 1.0f / 2.4f) - 0.055f, a * 12.92f, a <= 0.0031308f);
    }
    static float3 decoded(float3 v) {
        float3 a = abs(v);
        return sign(v) * select(pow((a + 0.055f) / 1.055f, 2.4f), a / 12.92f, a <= 0.04045f);
    }

    [[stitchable]] float4 otosToneCurve(coreimage::sample_t s, float4 a, float4 b, float2 c) {
        const float x[10] = { \(ToneCurve.Point.allCases.map { "\($0.tone)f" }.joined(separator: ", ")) };
        float y[10] = { a.x, a.y, a.z, a.w, b.x, b.y, b.z, b.w, c.x, c.y };
        float m[10];
        for (int k = 0; k < 10; k++) {
            int low = max(k - 1, 0), high = min(k + 1, 9);
            m[k] = (y[high] - y[low]) / (x[high] - x[low]);
        }
        float3 tones = encoded(s.rgb);
        float3 out;
        for (int channel = 0; channel < 3; channel++) {
            float t = tones[channel];
            if (t < 0.0f) { out[channel] = y[0] + m[0] * t; continue; }
            if (t > 1.0f) { out[channel] = y[9] + m[9] * (t - 1.0f); continue; }
            int i = 0;
            while (i < 8 && t > x[i + 1]) i++;
            float h = x[i + 1] - x[i], u = (t - x[i]) / h, u2 = u * u, u3 = u2 * u;
            out[channel] = (2.0f * u3 - 3.0f * u2 + 1.0f) * y[i] + (u3 - 2.0f * u2 + u) * h * m[i]
                + (3.0f * u2 - 2.0f * u3) * y[i + 1] + (u3 - u2) * h * m[i + 1];
        }
        return float4(decoded(out), s.a);
    }

    static float3 cubeRooted(float3 t) {
        return select(7.787037f * t + 16.0f / 116.0f, pow(max(t, 0.0f), 1.0f / 3.0f), t > 0.008856452f);
    }
    static float3 cubed(float3 t) {
        return select((t - 16.0f / 116.0f) / 7.787037f, t * t * t, t > 0.2068966f);
    }

    [[stitchable]] float4 otosColorMixer(coreimage::sample_t s, float2 all, float4 hueA, float4 hueB,
                                         float4 saturationA, float4 saturationB, float4 luminanceA, float4 luminanceB) {
        const float3 luma = float3(0.2126f, 0.7152f, 0.0722f);
        const float3 white = float3(0.9504559f, 1.0f, 1.0890578f);
        float3 e = encoded(s.rgb);
        float spread = max(e.r, max(e.g, e.b)) - min(e.r, min(e.g, e.b));
        float grey = dot(luma, e);
        e = grey + (e - grey) * (1.0f + all.x + all.y * max(0.0f, 1.0f - spread));
        // Under black a tone runs straight on, as it does out of the mixer.
        float3 rgb = select(decoded(e), e / 12.92f, e < 0.0f);
        float3 xyz = float3(dot(float3(0.4123908f, 0.3575843f, 0.1804808f), rgb),
                            dot(float3(0.2126390f, 0.7151687f, 0.0721923f), rgb),
                            dot(float3(0.0193308f, 0.1191948f, 0.9505322f), rgb));
        float3 f = cubeRooted(xyz / white);
        float2 ab = float2(500.0f * (f.x - f.y), 200.0f * (f.y - f.z));
        float lightness = 116.0f * f.y - 16.0f, chroma = length(ab);
        if (chroma <= 0.01f) return float4(rgb, s.a);

        const float centre[8] = { \(ColorMixer.Color.allCases.map { "\($0.degrees)f" }.joined(separator: ", ")) };
        float hue[8] = { hueA.x, hueA.y, hueA.z, hueA.w, hueB.x, hueB.y, hueB.z, hueB.w };
        float saturation[8] = { saturationA.x, saturationA.y, saturationA.z, saturationA.w,
                                saturationB.x, saturationB.y, saturationB.z, saturationB.w };
        float luminance[8] = { luminanceA.x, luminanceA.y, luminanceA.z, luminanceA.w,
                               luminanceB.x, luminanceB.y, luminanceB.z, luminanceB.w };
        float degrees = atan2(ab.y, ab.x) * 57.29577951f;
        if (degrees < 0.0f) degrees += 360.0f;
        int i = 7;
        for (int k = 0; k < 7; k++) if (degrees >= centre[k] && degrees < centre[k + 1]) i = k;
        int j = (i + 1) % 8;
        float along = degrees - centre[i], width = centre[j] - centre[i];
        if (along < 0.0f) along += 360.0f;
        if (width < 0.0f) width += 360.0f;
        float t = along / width;
        // A color at chroma 60 is moved in full; a grayer one by less.
        float bySaturation = chroma / (chroma + 8.0f) * (68.0f / 60.0f);
        float byLuminance = chroma / (chroma + 40.0f) * (100.0f / 60.0f);
        float angle = (degrees + mix(hue[i], hue[j], t) * 30.0f) / 57.29577951f;
        chroma *= 1.0f + mix(saturation[i], saturation[j], t) * bySaturation;
        lightness += mix(luminance[i], luminance[j], t) * 20.0f * byLuminance;

        float fy = (lightness + 16.0f) / 116.0f;
        xyz = cubed(float3(fy + chroma * cos(angle) / 500.0f, fy, fy - chroma * sin(angle) / 200.0f)) * white;
        rgb = float3(dot(float3(3.2409699f, -1.5373832f, -0.4986108f), xyz),
                     dot(float3(-0.9692436f, 1.8759675f, 0.0415551f), xyz),
                     dot(float3(0.0556301f, -0.2039770f, 1.0569715f), xyz));
        return float4(rgb, s.a);
    }
    """
}

nonisolated enum ColorGradeError: Error, Equatable {
    case kernelMissing(String)
}
